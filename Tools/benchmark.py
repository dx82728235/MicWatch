#!/usr/bin/env python3
"""Compare the recorded import and local sources using one macOS Release replay."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BASE = 'dfb656a490150447c19228f0b41e9a5d7013bebd'
PROBE = 'Tests/MicWatchTests/PerformanceProbeTests.swift'


def benchmark(version):
    with tempfile.TemporaryDirectory(prefix='micwatch-bench-') as name:
        dest = Path(name)
        if version == 'current':
            shutil.copytree(ROOT / 'Sources', dest / 'Sources')
            shutil.copy(ROOT / 'Package.swift', dest)
            probe_source = (ROOT / PROBE).read_text()
        else:
            archive = subprocess.check_output(['git', 'archive', BASE, 'Package.swift', 'Sources'], cwd=ROOT)
            subprocess.run(['tar', '-xf', '-'], cwd=dest, input=archive, check=True)
            # Reuse the benchmark fixture at the old model boundary.
            probe_source = (ROOT / PROBE).read_text().replace('SubtitleSnapshot(lines: lines)',
                                                              'SubtitleSnapshot(lines: lines, isNewSet: false)')
        (dest / PROBE).parent.mkdir(parents=True)
        (dest / PROBE).write_text(probe_source)
        # Expose the event boundary in the temporary copy. Keep logs off user storage.
        app = dest / 'Sources/MicWatch/App/AppState.swift'
        app.write_text(app.read_text().replace('private func handle(_ event:', 'func handle(_ event:'))
        log = dest / 'Sources/MicWatch/Core/Support/Log.swift'
        log.write_text(log.read_text().replace('Log.defaultLogURL()', 'URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bench.log")'))
        cache = dest / '.cache/clang/ModuleCache'
        cache.mkdir(parents=True)
        swift_module_cache = dest / '.cache/swift/ModuleCache'
        swift_module_cache.mkdir(parents=True)
        env = dict(os.environ, MICWATCH_BENCHMARK=name, TMPDIR=name + '/', HOME=name,
                   CLANG_MODULE_CACHE_PATH=str(cache), SWIFT_MODULE_CACHE_PATH=str(swift_module_cache))
        print('Running', version, flush=True)
        subprocess.run(['swift', 'test', '--disable-sandbox', '-c', 'release', '--filter', 'PerformanceProbeTests'], cwd=dest, env=env, check=True)


if __name__ == '__main__':
    for version in sys.argv[1:] or ['baseline', 'current']:
        if version not in ('baseline', 'current'):
            raise SystemExit('Expected baseline or current')
        benchmark(version)
