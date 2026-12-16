# Hardware Measurements — Kindle Paperwhite 4 (2018)

Device: Kindle Paperwhite 4 (10th Gen)
- CPU: NXP i.MX6SLX, single-core 1 GHz ARMv7-A Cortex-A9 + NEONv1
- RAM: 490 MB total (~60 MB practical headroom alongside KOReader)
- OS: Amazon Kindle Linux (ARMv7 hard-float), KOReader v2026.03

## Daemon Measurements (measured via `/proc/<pid>/status`)

| mode | binary | weights | peak RAM (`VmHWM`) | idle RAM (`VmRSS`) | infer / page | bubble rescue |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `320px` INT8 | 1.7 MB | 2.5 MB | **21.9 MB** | **8.7 MB** | **602–616 ms** | `< 2 ms` |
| `416px` INT8 | 1.7 MB | 2.5 MB | **32.0 MB** | **9.8 MB** | **1009–1024 ms** | `< 2 ms` |

## Why INT8 NCNN won

- TFLite 640px (Python/LiteRT) hit **112 MB** RSS and got OOM-killed under a strict 60 MB zero-swap cgroup cap.
- Static musl C++ + NCNN INT8 eliminates Python, dynamic library mismatches on Kindle libc, and uses ~3x less RAM.
- Running the daemon at `nice -n 15` with a 3-page background preloader hides the 0.6s/1.0s inference completely during normal reading (0 ms wait on page flips).
