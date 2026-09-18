// HIP GPU load generator for MI-series thermal/power/stability tests.
// Build: hipcc -O3 -std=c++17 -o mi_gpu_load mi_gpu_load.cpp
//
// Duty-cycle controls approximate GPU busy% (50/80/100). At 100% kernels
// stay in flight on multiple streams.

#include <hip/hip_runtime.h>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#define HIP_CHECK(cmd)                                                         \
  do {                                                                         \
    hipError_t e = (cmd);                                                      \
    if (e != hipSuccess) {                                                     \
      fprintf(stderr, "HIP error %s:%d: %s\n", __FILE__, __LINE__,             \
              hipGetErrorString(e));                                           \
      std::exit(1);                                                            \
    }                                                                          \
  } while (0)

__global__ void fma_kernel(float *a, float *b, float *c, int n, int iters) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  int stride = gridDim.x * blockDim.x;
  for (; i < n; i += stride) {
    float x = a[i];
    float y = b[i];
    float z = c[i];
    for (int k = 0; k < iters; ++k) {
      x = fmaf(x, y, z);
      y = fmaf(y, z, x);
      z = fmaf(z, x, y);
    }
    c[i] = x + y + z;
  }
}

struct Opts {
  int device = 0;
  int util = 100;
  int duration_s = 60;
  int n_elems = 64 * 1024 * 1024; // 256 MiB * 3 buffers ~ 768 MiB
  int iters = 64;
  int streams = 2;
  int period_ms = 200;
};

static void usage(const char *argv0) {
  fprintf(stderr,
          "Usage: %s [--device N] [--util 0-100] [--duration SEC]\n"
          "          [--elems N] [--iters N] [--streams N] [--period-ms N]\n",
          argv0);
}

static Opts parse(int argc, char **argv) {
  Opts o;
  for (int i = 1; i < argc; ++i) {
    auto need = [&](const char *name) {
      if (i + 1 >= argc) {
        fprintf(stderr, "missing value for %s\n", name);
        std::exit(2);
      }
      return argv[++i];
    };
    if (!strcmp(argv[i], "--device"))
      o.device = std::atoi(need("--device"));
    else if (!strcmp(argv[i], "--util"))
      o.util = std::atoi(need("--util"));
    else if (!strcmp(argv[i], "--duration"))
      o.duration_s = std::atoi(need("--duration"));
    else if (!strcmp(argv[i], "--elems"))
      o.n_elems = std::atoi(need("--elems"));
    else if (!strcmp(argv[i], "--iters"))
      o.iters = std::atoi(need("--iters"));
    else if (!strcmp(argv[i], "--streams"))
      o.streams = std::atoi(need("--streams"));
    else if (!strcmp(argv[i], "--period-ms"))
      o.period_ms = std::atoi(need("--period-ms"));
    else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
      usage(argv[0]);
      std::exit(0);
    } else {
      fprintf(stderr, "unknown arg: %s\n", argv[i]);
      usage(argv[0]);
      std::exit(2);
    }
  }
  if (o.util < 0)
    o.util = 0;
  if (o.util > 100)
    o.util = 100;
  return o;
}

int main(int argc, char **argv) {
  Opts o = parse(argc, argv);
  int ndev = 0;
  HIP_CHECK(hipGetDeviceCount(&ndev));
  if (o.device < 0 || o.device >= ndev) {
    fprintf(stderr, "device %d out of range (count=%d)\n", o.device, ndev);
    return 2;
  }
  HIP_CHECK(hipSetDevice(o.device));
  hipDeviceProp_t prop{};
  HIP_CHECK(hipGetDeviceProperties(&prop, o.device));
  fprintf(stderr, "device=%d name=%s util=%d duration=%ds elems=%d iters=%d\n",
          o.device, prop.name, o.util, o.duration_s, o.n_elems, o.iters);

  if (o.util == 0) {
    std::this_thread::sleep_for(std::chrono::seconds(o.duration_s));
    return 0;
  }

  size_t bytes = static_cast<size_t>(o.n_elems) * sizeof(float);
  float *a = nullptr, *b = nullptr, *c = nullptr;
  HIP_CHECK(hipMalloc(&a, bytes));
  HIP_CHECK(hipMalloc(&b, bytes));
  HIP_CHECK(hipMalloc(&c, bytes));
  HIP_CHECK(hipMemset(a, 1, bytes));
  HIP_CHECK(hipMemset(b, 2, bytes));
  HIP_CHECK(hipMemset(c, 0, bytes));

  std::vector<hipStream_t> streams(o.streams);
  for (int i = 0; i < o.streams; ++i)
    HIP_CHECK(hipStreamCreate(&streams[i]));

  int block = 256;
  int grid = std::min((o.n_elems + block - 1) / block, 65535);

  auto t0 = std::chrono::steady_clock::now();
  auto deadline = t0 + std::chrono::seconds(o.duration_s);

  const double period = o.period_ms / 1000.0;
  const double busy_target =
      (o.util >= 100) ? period : period * (o.util / 100.0);

  while (std::chrono::steady_clock::now() < deadline) {
    auto period_start = std::chrono::steady_clock::now();
    auto busy_until = period_start + std::chrono::duration<double>(busy_target);
    int s = 0;
    while (std::chrono::steady_clock::now() < busy_until &&
           std::chrono::steady_clock::now() < deadline) {
      fma_kernel<<<grid, block, 0, streams[s % o.streams]>>>(a, b, c, o.n_elems,
                                                             o.iters);
      HIP_CHECK(hipStreamSynchronize(streams[s % o.streams]));
      ++s;
    }
    auto elapsed = std::chrono::duration<double>(
                       std::chrono::steady_clock::now() - period_start)
                       .count();
    if (elapsed < period)
      std::this_thread::sleep_for(
          std::chrono::duration<double>(period - elapsed));
  }

  for (int i = 0; i < o.streams; ++i)
    HIP_CHECK(hipStreamDestroy(streams[i]));
  HIP_CHECK(hipFree(a));
  HIP_CHECK(hipFree(b));
  HIP_CHECK(hipFree(c));
  auto elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() -
                                               t0)
                     .count();
  fprintf(stderr, "completed in %.1fs\n", elapsed);
  return 0;
}
