"""Stage sources and a built local XCFramework into a new package outside Git.
SwiftPM binary target paths must stay within their package. No dependency binary
is placed in the versioned source checkout.
"""
from __future__ import annotations
import argparse
import plistlib
import shutil
from pathlib import Path


def stage_ios_static_library(slice_dir: Path, row: dict) -> None:
    """Expose OpenCV as a static library so iOS does not embed its framework."""
    framework = slice_dir / row['LibraryPath']
    if framework.suffix != '.framework':
        return
    binary = (framework / framework.stem).resolve()
    headers = (framework / 'Headers').resolve()
    if framework.resolve() not in binary.parents or framework.resolve() not in headers.parents:
        raise ValueError('iOS framework binary and headers must be inside the framework')
    library = 'libopencv2.a'
    shutil.copyfile(binary, slice_dir / library)
    shutil.copytree(headers, slice_dir / 'Headers' / 'opencv2')
    shutil.rmtree(framework)
    row['LibraryPath'] = library
    row['HeadersPath'] = 'Headers'



def stage(framework, output, *, mobile_only=False):
    framework=framework.resolve();output=output.resolve()
    source=Path(__file__).resolve().parent.parent
    if output==source or source in output.parents or output in source.parents:
        raise ValueError('Stage outside the source tree')
    if any((parent/'.git').exists() for parent in [output]+list(output.parents)):
        raise ValueError('Staging output must stay outside Git checkouts')
    if output.exists(): raise ValueError('Output exists; refusing overwrite')
    if framework==output or framework in output.parents:
        raise ValueError('Staging output must not be inside the source XCFramework')
    if not framework.is_dir() or framework.suffix!='.xcframework':
        raise ValueError('Expected a built .xcframework directory')
    info=plistlib.loads((framework/'Info.plist').read_bytes())
    libraries=info.get('AvailableLibraries',[])
    slices={(row.get('SupportedPlatform'),row.get('SupportedPlatformVariant','')) for row in libraries}
    required = {('ios', ''), ('ios', 'simulator')}
    if not mobile_only:
        required.add(('macos', ''))
    if not required.issubset(slices):
        raise ValueError('Missing required XCFramework platform slices')
    for row in libraries:
        identifier=row['LibraryIdentifier'];library=row['LibraryPath']
        path=(framework/identifier/library).resolve()
        if framework not in path.parents or not path.exists():
            raise ValueError('Missing or invalid library path in XCFramework')
    # Copy the analysis package too: the optional CLI depends on its Grouping API.
    shutil.copytree(source,output,ignore=shutil.ignore_patterns('.build','.swiftpm','__pycache__','.DS_Store','Artifacts'))
    artifacts=output/'SIFTBridge/Artifacts';artifacts.mkdir()
    staged_framework = artifacts / 'opencv2.xcframework'
    shutil.copytree(framework, staged_framework, symlinks=True)
    for row in libraries:
        if row['SupportedPlatform'] == 'ios':
            stage_ios_static_library(staged_framework / row['LibraryIdentifier'], row)
    (staged_framework / 'Info.plist').write_bytes(plistlib.dumps(info))
    return output/'SIFTBridge'


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('framework',type=Path)
    parser.add_argument('output',type=Path,help='New external staging root, outside the source tree')
    parser.add_argument('--mobile-only', action='store_true', help='Allow staging without a macOS slice')
    args=parser.parse_args()
    try:
        package=stage(args.framework, args.output, mobile_only=args.mobile_only)
    except (ValueError,OSError) as error:
        parser.error(str(error))
    print('Add this local package to the app: '+str(package))
    print('Use its NativeSIFT library product; XCFramework selection is automatic.')


if __name__=='__main__':main()
