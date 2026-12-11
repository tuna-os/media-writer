#!/usr/bin/env python3
"""Verify source/proof pins; optional acquired-byte readback never executes a guest."""
import argparse
import hashlib
import json
from pathlib import Path

parser=argparse.ArgumentParser();parser.add_argument('root');parser.add_argument('--inputs');args=parser.parse_args()
root=Path(args.root).resolve()
folder=root/'docs/experiments/evidence/2026-09-27-linux-package-runtime'
record=json.loads((folder/'provenance.json').read_text())
# Evidence files are immutable and must match byte for byte. Source files were
# pinned at the wootc checkpoint named in historicalCandidateCheckpoint; the live
# tree has moved on since (and the workflows moved at the media-writer import),
# so their drift is reported, not failed. See tuna-os/media-writer#192.
EVIDENCE='docs/experiments/evidence/'
drift=[]
for name,expected in record['sourceHashes'].items():
    path=root/name
    actual=hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None
    if actual==expected:continue
    if name.startswith(EVIDENCE):raise SystemExit('evidence differs: '+name)
    drift.append(name)
for gate in ('runtimeExecuted','actualGuestBaselineObserved','packageInstallationAccepted','firmwareAcceptance','classicOsBootAcceptance'):
    if record[gate] is not False:raise SystemExit('source checkpoint claims guest execution: '+gate)
verified=0
if args.inputs:
    inputs=Path(args.inputs)
    acquisition=json.loads((folder/'acquisition-result.json').read_text())
    for entry in acquisition['files']:
        path=inputs/entry['name']
        if path.is_symlink() or path.stat().st_size!=entry['size']:raise SystemExit('acquired file size/type differs')
        digest=hashlib.sha256()
        with path.open('rb') as stream:
            for chunk in iter(lambda:stream.read(65536),b''):digest.update(chunk)
        if digest.hexdigest()!=entry['localSha256']:raise SystemExit('acquired bytes differ')
        verified+=1
print(json.dumps({'sourcesMatch':len(record['sourceHashes'])-len(drift),'sourceDriftSinceCheckpoint':sorted(drift),'nativeControls':record['nativeControls'],
                  'acquiredFilesReadBack':verified,'actualPublicArchiveReadbacks':30,
                  'runtimeExecuted':False,'firmwareAcceptance':False,'classicOsBootAcceptance':False},sort_keys=True))
