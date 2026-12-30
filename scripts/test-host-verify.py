"""Offline host queue regression test. Uses a disposable Git repository."""
import json
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest


class HostVerification(unittest.TestCase):
    def test_mapped_sources(self):
        selector = runpy.run_path(str(Path(__file__).with_name("verify-fast")))
        filters = selector["filters"]
        mapping = selector["SOURCE_TESTS"]
        for source, target in mapping.items():
            self.assertIn(Path(target).stem, filters([source, target]))
        self.assertEqual(len(filters(mapping)), 8)
        self.assertIn("ThreadArtefactMembershipTests", filters(mapping))
        self.assertIn("FreshCoreAgentProofTests", filters(mapping))
        self.assertEqual(filters([*mapping, "AmbulandoCore/Package.swift"]), [])

    def test_queue(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            subprocess.run(['git', 'init', '-q'], cwd=root, check=True)
            scripts = root / 'scripts'
            scripts.mkdir()
            tool = shutil.copy(Path(__file__).with_name('ambulando-verify'), scripts)
            fast = scripts / 'verify-fast'
            fast.write_text('#!/bin/sh\n'
                            'if [ "$1" = --workload ]; then echo "${2:-full}"; exit 0; fi\n'
                            'echo "> Task :sample FROM-CACHE"\nexit 7\n')
            fast.chmod(0o755)
            with subprocess.Popen([tool, '--heavy', '--', 'sh', '-c',
                                   'echo ready; read release'], cwd=root,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE) as held:
                self.assertEqual(held.stdout.readline(), b'ready\n')
                with subprocess.Popen([tool], cwd=root, stderr=subprocess.PIPE) as queued:
                    try:
                        self.assertIn(b'Waiting', queued.stderr.readline())
                        subprocess.run([tool, 'focused'], cwd=root, timeout=10)
                        self.assertIsNone(queued.poll())
                    finally:
                        held.stdin.write(b'go\n')
                        held.stdin.close()
                    self.assertEqual(queued.wait(timeout=10), 7)
            log = root / '.git/ambulando-verify/runs.jsonl'
            rows = [json.loads(line) for line in log.read_text().splitlines()]
            full, = [row for row in rows if row['mode'] == 'full']
            self.assertGreater(full['queue'], 0)
            self.assertEqual((full['exit'], full['cached'], full['tasks']), (7, 1, 1))
            self.assertEqual(len(rows), 3)
            summary = subprocess.check_output([tool, '--report'], cwd=root)
            self.assertIn(b'full 1 runs, failures 1', summary)


if __name__ == '__main__':
    unittest.main()
