#!/usr/bin/env python3
"""Deterministic optimized-core benchmark. No microphone, Keychain, or external API."""
import argparse
import hashlib
import http.server
from itertools import groupby
import json
import os
from pathlib import Path
import platform
import selectors
import subprocess
import sys
import tempfile
import threading
import time
import wave

import benchmark_metrics as memory

ROOT = Path(__file__).resolve().parent.parent
BUDGET_FILE = ROOT / 'scripts/ci-memory/budgets.json'
FIXTURES = {'short': 60, 'long': 600, 'chunked': 10800}
CYCLES = 3
SCHEDULE = [('warmup', 0), ('idle_before', 0)] + [
    (f'{name}_upload', cycle) for cycle in range(1, CYCLES + 1) for name in FIXTURES
] + [('idle_after', 0)]
PHASES = tuple(dict.fromkeys(phase for phase, _ in SCHEDULE))
PROTOCOL_VERSION = 4
WORDS_PER_SECOND = 6
WORKLOAD_TIMEOUT_SECONDS = 900
RESPONSE_CASES = [('short', 60, 0), ('long', 600, 0)] + [
    ('chunked', min(600, 10800 - start), start) for start in range(0, 10800, 600)
]
EXPECTED_UPLOADS = (1 + CYCLES) * len(RESPONSE_CASES)  # Include warm-up.


def response_payload(seconds, offset):
    words = [dict(word=f'word{offset * WORDS_PER_SECOND + index}',
                  start=index / WORDS_PER_SECOND + 0.01, end=index / WORDS_PER_SECOND + 0.15)
             for index in range(seconds * WORDS_PER_SECOND)]
    return json.dumps(dict(text=' ' + ' '.join(word['word'] for word in words) + ' ',
                           language='en', words=words), separators=(',', ':')).encode()


def load_budgets():
    limits = json.loads(BUDGET_FILE.read_text())
    if set(limits) != {'idle_peak_mib', 'active_peak_mib', 'idle_growth_mib', 'bundle_mib'}:
        raise ValueError('Unexpected memory budget keys')
    for value in limits.values():
        memory.positive(str(value))
    return limits


def check_budgets(summary, bundle_bytes, limits):
    failures = memory.check_limits(summary, limits['idle_peak_mib'], limits['active_peak_mib'], limits['idle_growth_mib'])
    if bundle_bytes > limits['bundle_mib'] * memory.MIB:
        failures.append(f"Packaged app exceeds {limits['bundle_mib']:g} MiB file-byte limit")
    return failures


def summarize_workload(samples):
    # An aggregate phase can look complete even if the sampler missed an entire cycle.
    observed = []
    for (phase, cycle), rows in groupby(samples, key=lambda row: (row['phase'], row['cycle'])):
        if sum(1 for _ in rows) < 2:
            raise RuntimeError(f'Insufficient contiguous samples for {phase} cycle {cycle}')
        observed.append((phase, cycle))
    if observed != SCHEDULE:
        raise RuntimeError(f'Incomplete or out-of-order benchmark phases: {observed}')
    return memory.summarize(samples, PHASES)


class FixtureServer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        try:
            if self.path != '/transcriptions' or self.headers.get('Authorization') != 'Bearer benchmark-fixture-key':
                raise ValueError('Unexpected endpoint or credential')
            remaining = total = int(self.headers['Content-Length'])
            with self.server.lock:
                index = self.server.started % len(RESPONSE_CASES)
                self.server.started += 1
            _, seconds, _ = RESPONSE_CASES[index]
            # Require the expected upload order while allowing WAV/multipart overhead.
            if not seconds * 32000 < total < seconds * 32000 + 12_000:
                raise ValueError(f'Unexpected multipart size: {total}')
            prefix = bytearray()
            while remaining:
                chunk = self.rfile.read(min(65536, remaining))
                if not chunk:
                    raise ValueError('Incomplete upload')
                if len(prefix) < 1024:
                    prefix.extend(chunk[:1024 - len(prefix)])
                remaining -= len(chunk)
                time.sleep(0.002)  # Fixed receiver pacing, not real network latency.
            if b'whisper-large-v3-turbo' not in prefix or b'RIFF' not in prefix:
                raise ValueError('Missing production multipart fields or WAV header')
            prompt_header = b'name="prompt"\r\n\r\n'
            if index > 2:  # Preceding text only after the first chunk.
                previous = json.loads(self.server.responses[index - 1])['text'].strip().encode()[-224:]
                if prompt_header + previous + b'\r\n' not in prefix:
                    raise ValueError('Missing or incorrect preceding-text context')
            elif prompt_header in prefix:
                raise ValueError('Unexpected preceding-text context on first upload')
            if b'timestamp_granularities' in prefix:
                raise ValueError('Word timestamps should not be requested')
            time.sleep(0.25)
            body = self.server.responses[index]
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            self.server.completed.append(total)
        except Exception as error:
            self.server.errors.append(str(error))
            self.send_error(500, 'Invalid benchmark request')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / 'work/ci-performance')
    args = parser.parse_args()
    if platform.system() != 'Darwin':
        raise RuntimeError('macOS runner required')
    args.output.mkdir(parents=True, exist_ok=True)
    output = args.output.resolve()
    for name in ('report.json', 'report.md', 'samples.json'):
        (output / name).unlink(missing_ok=True)
    try:
        run(output)
    except Exception as error:
        if not (output / 'report.json').exists():
            write_failure(output, error)
        raise


def write_failure(output, error):
    report = dict(protocol_version=PROTOCOL_VERSION, incomplete=True, failures=[str(error)],
                  commit=subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip())
    markdown = f"# CI resource benchmark\n\n**FAIL: {error}**\n\nThe workload is incomplete; partial samples are diagnostic data, not a baseline.\n"
    (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    (output / 'report.md').write_text(markdown)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            stream.write(markdown)


def run(output):
    limits = load_budgets()
    bundle = ROOT / '.build/ci/Sotto.app'
    executable = bundle / 'Contents/MacOS/sotto'
    if not executable.is_file() or not executable.stat().st_size:
        raise RuntimeError(f'Packaged {executable} is required for the bundle-size check')
    bundle_bytes = sum(p.stat().st_size for p in bundle.rglob('*') if p.is_file())
    binary = output / 'core-benchmark'
    subprocess.run(['swiftc', '-O', '-whole-module-optimization', '-swift-version', '6', '-parse-as-library',
                    '-module-name', 'SottoCore', *map(str, sorted((ROOT / 'Sources/SottoCore').glob('*.swift'))),
                    str(ROOT / 'scripts/ci-memory/Runner.swift'), '-o', str(binary)], check=True)
    samples = []
    with tempfile.TemporaryDirectory(prefix='sotto-ci-benchmark-') as temporary:
        fixture = Path(temporary)
        fixtures = {}
        for name, seconds in FIXTURES.items():
            path = fixture / (name + '.wav')
            with wave.open(str(path), 'wb') as audio:
                audio.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
                for _ in range(seconds):
                    audio.writeframesraw(bytes(32000))
            with path.open('rb') as stream:
                digest = hashlib.sha256()
                while block := stream.read(1_048_576):
                    digest.update(block)
            fixtures[name] = dict(seconds=seconds, bytes=path.stat().st_size, sha256=digest.hexdigest())
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), FixtureServer)
        server.completed, server.errors = [], []
        server.started, server.lock = 0, threading.Lock()
        server.responses = [response_payload(seconds, start) for _, seconds, start in RESPONSE_CASES]
        response_fixtures = [dict(workload=name, seconds=seconds, start_seconds=start,
                                  words=seconds * WORDS_PER_SECOND, bytes=len(body), sha256=hashlib.sha256(body).hexdigest())
                             for (name, seconds, start), body in zip(RESPONSE_CASES, server.responses)]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        process = subprocess.Popen([str(binary), str(fixture), f'http://127.0.0.1:{server.server_port}/transcriptions'],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            sampler = memory.Sampler(process.pid, binary)
            selector = selectors.DefaultSelector()
            selector.register(process.stdout, selectors.EVENT_READ)
            phase, cycle = None, 0
            deadline = time.monotonic() + WORKLOAD_TIMEOUT_SECONDS
            while process.poll() is None:
                if time.monotonic() > deadline:
                    raise RuntimeError('Benchmark host timed out')
                if selector.select(timeout=0.02):
                    line = process.stdout.readline()
                    if line:
                        event = json.loads(line)
                        phase, cycle = event['phase'], event['cycle']
                        if phase not in PHASES:
                            raise RuntimeError(f'Unknown phase: {phase}')
                        print(f'{phase} (cycle {cycle})', flush=True)
                if phase:
                    try:
                        samples.append(dict(sampler.read(), phase=phase, cycle=cycle))
                    except RuntimeError:
                        if process.poll() is None:
                            raise
            if process.returncode != 0:
                raise RuntimeError('Benchmark host failed: ' + process.stderr.read())
            if server.errors or len(server.completed) != EXPECTED_UPLOADS:
                raise RuntimeError(f'Fixture server failed: {server.errors}; completed {len(server.completed)}/{EXPECTED_UPLOADS}')
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)
            server.shutdown()
            server.server_close()
            (output / 'samples.json').write_text(json.dumps(samples) + '\n')
    summary = summarize_workload(samples)
    failures = check_budgets(summary, bundle_bytes, limits)
    report = dict(protocol_version=PROTOCOL_VERSION, workload='optimized production core with deterministic loopback HTTP fixture; not the menu-bar app',
                  commit=subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
                  dirty=bool(subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT, text=True).strip()),
                  runner=os.environ.get('RUNNER_NAME', 'local'), architecture=platform.machine(), macos=platform.mac_ver()[0],
                  image=os.environ.get('ImageVersion', 'local'),
                  swift=subprocess.check_output(['swiftc', '--version'], text=True, stderr=subprocess.STDOUT).strip(),
                  fixtures=fixtures, response_fixtures=response_fixtures, workload_timeout_seconds=WORKLOAD_TIMEOUT_SECONDS,
                  summary=summary, limits=limits, failures=failures, bundle_bytes=bundle_bytes,
                  run_url=(f"https://github.com/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
                           if 'GITHUB_RUN_ID' in os.environ else None))
    lines = ['# CI resource benchmark', '', report['workload'], '',
             f"Commit `{report['commit']}` · {report['architecture']} · macOS {report['macos']} · image `{report['image']}`", '',
             *memory.summary_table(summary)]
    lines += ['', f'Packaged native app: {bundle_bytes:,} file bytes.',
              'Protocol v4: six timestamped words per second (64,800 unique words per three-hour recording); one warm-up of all workloads, then three cycles each of 60-second, 600-second, and three-hour deterministic PCM WAV fixtures. The three-hour recording uses 18 contiguous uploads, exercising decoding, pause scanning, preceding-text context, multipart construction, and archive completion. All 80 uploads must complete.',
              'Five-second idle windows before/after; 20 ms sampling. Fixture server: 2 ms per 64 KiB read + 250 ms response delay. Server/sampler excluded. No microphone, Keychain, clipboard, UI, Groq service, or real transcription inference.',
              f"Checked-in budgets: idle {limits['idle_peak_mib']} MiB; active {limits['active_peak_mib']} MiB; retained idle growth {limits['idle_growth_mib']} MiB; packaged app {limits['bundle_mib']} MiB. Memory and size fail CI; CPU is reported, not gated on noisy shared runners.",
              '**' + ('FAIL: ' + '; '.join(failures) if failures else 'PASS') + '**', '']
    markdown = '\n'.join(lines)
    (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    (output / 'report.md').write_text(markdown)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            stream.write(markdown)
    print(markdown)
    if failures:
        raise RuntimeError('; '.join(failures))


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        sys.exit(f'CI resource benchmark failed: {error}')
