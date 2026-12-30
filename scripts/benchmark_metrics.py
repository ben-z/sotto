"""Shared, offline resource accounting for the CI and live Sotto benchmarks."""
import argparse
import ctypes
import math
import os
from pathlib import Path
import statistics
import time

MIB = 1024 * 1024
PHASES = ('idle_before', 'recording', 'transcribing', 'idle_after')


class Usage(ctypes.Structure):
    # macOS SDK sys/resource.h, rusage_info_v0 (RUSAGE_INFO_V0 = 0).
    _fields_ = [('uuid', ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64) for name in (
            'user_time', 'system_time', 'pkg_idle_wkups', 'interrupt_wkups',
            'pageins', 'wired_size', 'resident_size', 'phys_footprint',
            'proc_start_abstime', 'proc_exit_abstime')]


class Timebase(ctypes.Structure):
    _fields_ = [('numer', ctypes.c_uint32), ('denom', ctypes.c_uint32)]


class Sampler:
    def __init__(self, pid, binary):
        self.pid = pid
        self.lib = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
        system = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
        timebase = Timebase()
        system.mach_timebase_info.argtypes = [ctypes.POINTER(Timebase)]
        if system.mach_timebase_info(ctypes.byref(timebase)) != 0 or not timebase.denom:
            raise RuntimeError('Cannot obtain the macOS CPU timer timebase.')
        # rusage_info CPU counters use Mach ticks, not nanoseconds on Apple Silicon.
        self.seconds_per_tick = timebase.numer / timebase.denom / 1e9
        self.lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        self.lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
        path = ctypes.create_string_buffer(4096)
        if self.lib.proc_pidpath(pid, path, len(path)) <= 0:
            raise RuntimeError('Cannot inspect target PID; is Sotto running?')
        if Path(os.fsdecode(path.value)).resolve() != binary.resolve():
            raise RuntimeError('PID does not belong to the specified Sotto app.')
        self.started = self.read()['process_start']

    def read(self):
        usage = Usage()
        if self.lib.proc_pid_rusage(self.pid, 0, ctypes.byref(usage)) != 0:
            raise RuntimeError(f'Cannot sample PID {self.pid}: {os.strerror(ctypes.get_errno())}')
        if hasattr(self, 'started') and usage.proc_start_abstime != self.started:
            raise RuntimeError('Target PID was reused; refusing to measure or signal it.')
        return dict(time=time.monotonic(), footprint_bytes=usage.phys_footprint,
                    rss_bytes=usage.resident_size,
                    cpu_seconds=(usage.user_time + usage.system_time) * self.seconds_per_tick,
                    process_start=usage.proc_start_abstime)

    def send(self, number):
        self.read()  # Check process identity immediately before signalling.
        os.kill(self.pid, number)


def summarize(samples, phases=PHASES):
    result = {}
    for phase in phases:
        rows = [row for row in samples if row['phase'] == phase]
        if len(rows) < 2:
            raise RuntimeError(f'Insufficient {phase} samples; no valid benchmark. Increase workload or sample faster.')
        # Sum adjacent intervals only: never count time between separate cycles.
        pairs = [(a, b) for a, b in zip(samples, samples[1:])
                 if a['phase'] == b['phase'] == phase and a['cycle'] == b['cycle']]
        elapsed = sum(b['time'] - a['time'] for a, b in pairs)
        if elapsed <= 0:
            raise RuntimeError(f'Insufficient contiguous {phase} samples.')
        cpu = sum(b['cpu_seconds'] - a['cpu_seconds'] for a, b in pairs)
        result[phase] = dict(samples=len(rows), sampled_seconds=elapsed,
                            footprint_median_mib=statistics.median(r['footprint_bytes'] for r in rows) / MIB,
                            footprint_peak_mib=max(r['footprint_bytes'] for r in rows) / MIB,
                            rss_peak_mib=max(r['rss_bytes'] for r in rows) / MIB,
                            cpu_percent=100 * cpu / elapsed)
    return result


def check_limits(summary, idle_limit, active_limit, growth_limit):
    failures = []
    for phase, values in summary.items():
        limit = idle_limit if phase.startswith('idle') else active_limit
        if values['footprint_peak_mib'] > limit:
            failures.append(f'{phase}: peak physical footprint exceeds {limit:g} MiB')
    growth = summary['idle_after']['footprint_median_mib'] - summary['idle_before']['footprint_median_mib']
    if growth > growth_limit:
        failures.append(f'Post-cycle idle growth {growth:.1f} MiB exceeds {growth_limit:g} MiB')
    return failures


def positive(value):
    number = float(value)
    if not math.isfinite(number) or number <= 0:
        raise argparse.ArgumentTypeError('must be finite and positive')
    return number


def summary_table(summary):
    lines = ['| Phase | Physical footprint median / peak (MiB) | Peak RSS (MiB) | CPU (% of one core) | Samples |',
             '| --- | ---: | ---: | ---: | ---: |']
    for phase, row in summary.items():
        lines.append(f"| {phase.replace('_', ' ')} | {row['footprint_median_mib']:.1f} / {row['footprint_peak_mib']:.1f} "
                     f"| {row['rss_peak_mib']:.1f} | {row['cpu_percent']:.2f} | {row['samples']} |")
    return lines
