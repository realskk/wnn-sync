# SPDX-License-Identifier: GPL-2.0-or-later
"""Stage an authenticated release in a separate package directory and build helpers."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

import re
import tarfile

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version',required=True)
    parser.add_argument('--sha256',required=True)
    parser.add_argument('--emacs',default='emacs')
    parser.add_argument('--packages',type=Path)
    parser.add_argument('--emacs-directory',type=Path,default=Path.home()/'.emacs.d')
    parser.add_argument('--platform')
    args=parser.parse_args()
    VERSION=args.version
    SHA256=args.sha256
    if not re.fullmatch(r'[0-9]+[.][0-9]+[.][0-9]+',VERSION):
        raise ValueError('Release version required')
    if not args.platform:
        args.platform=subprocess.check_output(
            [args.emacs,'-Q','--batch','--eval','(princ system-configuration)'],
            text=True,timeout=30).strip()
    if not args.packages:args.packages=args.emacs_directory/'elpa'
    source=Path(__file__).resolve().parent
    archive=source/('wnn-sync-'+VERSION+'.tar')
    if hashlib.sha256(archive.read_bytes()).hexdigest()!=SHA256:
        raise ValueError('Tar differs; no installation')
    with tarfile.open(archive) as tar:
        expected=tar.extractfile('wnn-sync-'+VERSION+'/manifest.json').read()
    base=Path.home()/'tmp/codex';base.mkdir(parents=True,exist_ok=True)
    job=Path(tempfile.mkdtemp(prefix='wnn-helper-fix-prepare-',dir=base))
    package=args.packages.expanduser().absolute()/('wnn-sync-'+VERSION)
    emacs_dir=args.emacs_directory.expanduser().absolute()
    if package.exists() or package.is_symlink():
        if package.is_symlink() or (package/'manifest.json').read_bytes()!=expected:
            raise ValueError('Existing target differs; no overwrite')
        for name,digest in json.loads(expected)['files'].items():
            file=package/name
            if file.is_symlink() or hashlib.sha256(file.read_bytes()).hexdigest()!=digest:
                raise ValueError('Existing target source differs: '+name)
    target=package
    if not target.exists():
        target.parent.mkdir(parents=True,exist_ok=True)
        stage=Path(tempfile.mkdtemp(prefix='.wnn-stage-',dir=target.parent))
        package=stage/target.name
    report=dict(phase='preparing',package=str(package),emacs=args.emacs,platform=args.platform,
                emacs_directory=str(emacs_dir),hostname=os.uname().nodename)
    def save():
        (job/'report.json').write_text(json.dumps(report,indent=2)+chr(10))
    save()
    print('Log: '+str(job),flush=True)
    env=dict(os.environ,WNN_FIX_PACKAGES=str(package.parent),WNN_FIX_PACKAGE=str(package),
             WNN_FIX_TAR=str(archive),WNN_FIX_DATA=str(emacs_dir),WNN_FIX_JOB=str(job),
             WNN_FIX_PLATFORM=args.platform)
    script=job/'prepare.el'
    script.write_text(""";;; -*- lexical-binding: t; -*-
(require 'cl-lib)
(require 'package)
(setq user-emacs-directory (file-name-as-directory (getenv "WNN_FIX_DATA"))
      package-user-dir (getenv "WNN_FIX_PACKAGES")
      package-load-list '((wnn-sync t))
      package-archives nil package-check-signature nil package-native-compile nil
      custom-file (expand-file-name "unused-custom.el" (getenv "WNN_FIX_JOB")))
(unless (equal system-configuration (getenv "WNN_FIX_PLATFORM"))
  (error "Current Emacs executable and platform differ"))
(cl-letf (((symbol-function 'make-network-process) (lambda (&rest _) (error "No network")))
          ((symbol-function 'open-network-stream) (lambda (&rest _) (error "No network"))))
  ;; Install without activating old packages or evaluating the user's init.
  (unless (file-directory-p (getenv "WNN_FIX_PACKAGE"))
    (package-install-file (getenv "WNN_FIX_TAR")))
  (add-to-list 'load-path (getenv "WNN_FIX_PACKAGE"))
  (require 'wnn-sync-build)
  (unless (file-in-directory-p (symbol-file 'wnn-sync-build-helpers) (getenv "WNN_FIX_PACKAGE"))
    (error "Wrong builder library"))
  (wnn-sync-build-helpers)
  (let ((deadline (+ (float-time) 180)))
    (while (and (process-live-p wnn-sync-build--process) (< (float-time) deadline))
      (accept-process-output wnn-sync-build--process 0.2)))
  (unless (and (eq (process-status wnn-sync-build--process) 'exit)
               (= (process-exit-status wnn-sync-build--process) 0))
    (with-current-buffer "*WnnSync helper build*" (princ (buffer-string)))
    (error "Helper build failed"))
  (require 'wnn-sync-runtime)
  (princ (format "Runtime ready: %s\n" (wnn-sync-runtime-path "fixed-frequency/"))))
""")
    try:
        # A prior installation is never overwritten. The builder verifies its source manifest.
        with (job/'prepare.log').open('w') as log:
            subprocess.run([args.emacs,'-Q','--batch','-l',str(script)],env=env,
                           stdout=log,stderr=subprocess.STDOUT,check=True,timeout=300)
        manifest_bytes=(package/'manifest.json').read_bytes()
        manifest=json.loads(manifest_bytes)
        if manifest['package_version']!=VERSION:raise ValueError('Wrong installed version')
        # Compare source files with the checked release, including a preexisting target.
        if manifest_bytes!=expected:raise ValueError('Installed source manifest differs')
        for name,digest in manifest['files'].items():
            relative=Path(name)
            if relative.is_absolute() or '..' in relative.parts:raise ValueError('Invalid manifest path')
            file=package/relative
            if file.is_symlink() or hashlib.sha256(file.read_bytes()).hexdigest()!=digest:
                raise ValueError('Installed source differs: '+name)
        key=hashlib.sha256(manifest_bytes+b'\0'+args.platform.encode()).hexdigest()
        runtime=emacs_dir/'wnn-sync/build'/key
        ready=json.loads((runtime/'ready.json').read_text())
        if ready['key']!=key or ready['platform']!=args.platform:raise ValueError('Wrong build identity')
        required=dict(ready['files'])
        for name,digest in manifest['files'].items():
            if name.startswith('helpers/') and name!='helpers/fixed-frequency/manifest.json':
                required[name]=digest
        for name in ('helpers/fixed-frequency/bin/metadata','helpers/fixed-frequency/tools/fixed-frequency-recover-only.py'):
            if name not in required:raise ValueError('Missing required helper')
        for name,digest in required.items():
            relative=Path(name)
            if relative.is_absolute() or '..' in relative.parts:raise ValueError('Invalid runtime path')
            file=runtime/relative
            if file.is_symlink() or hashlib.sha256(file.read_bytes()).hexdigest()!=digest:
                raise ValueError('Runtime differs: '+name)
        if target!=package:
            if target.exists() or target.is_symlink():raise ValueError('Concurrent installation')
            package.rename(target)
            stage.rmdir()
        report.update(phase='prepared',package=str(target),runtime=str(runtime),key=key)
        save()
    except BaseException:
        report['phase']='review-required';save()
        print('STOP. Keep files and report: '+str(job/'report.json'),flush=True)
        raise
    print('PREPARED '+VERSION+': '+str(job/'report.json'))
    print('Running Emacs is unchanged. Wait for synchronization/recovery to finish before restarting.')


if __name__=='__main__':main()
