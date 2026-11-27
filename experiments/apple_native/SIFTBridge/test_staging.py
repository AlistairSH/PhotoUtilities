"""Test packaging layout/refusal with synthetic manifests, not binary validity."""
import plistlib
import tempfile
from pathlib import Path
from stage_apple_package import stage


def main():
    with tempfile.TemporaryDirectory(prefix='sift-staging-') as folder:
        root=Path(folder);framework=root/'test.xcframework';framework.mkdir()
        libraries=[]
        for identifier,platform,variant in [('ios-arm64','ios',''),('ios-arm64-simulator','ios','simulator'),('macos-arm64','macos','')]:
            library=framework/identifier/'opencv2.framework';library.mkdir(parents=True)
            libraries.append({'LibraryIdentifier':identifier,'LibraryPath':'opencv2.framework','SupportedPlatform':platform,'SupportedPlatformVariant':variant})
        for identifier in ('ios-arm64','ios-arm64-simulator'):
            device=framework/identifier/'opencv2.framework'
            version=device/'Versions'/'A'
            (version/'Headers').mkdir(parents=True)
            (version/'Headers'/'core.hpp').write_text('// fixture')
            (version/'opencv2').write_bytes(b'fixture')
            (device/'Versions'/'Current').symlink_to('A')
            (device/'Headers').symlink_to('Versions/Current/Headers')
            (device/'opencv2').symlink_to('Versions/Current/opencv2')
        (framework/'Info.plist').write_bytes(plistlib.dumps({'AvailableLibraries':libraries}))
        try: stage(framework,framework/'recursive')
        except ValueError: pass
        else: raise AssertionError('Recursive artifact copy allowed')
        package=stage(framework,root/'staged')
        assert (package/'Sources/NativeSIFT/SIFT.swift').exists()
        assert (package/'Sources/Framewise/FramewiseApp.swift').is_file()
        assert (package/'Resources/AppIcon.png').is_file()
        assert (package/'Artifacts/opencv2.xcframework/Info.plist').exists()
        assert (package.parent/'Sources/NativePhotoCore/Grouping.swift').exists()
        staged=package/'Artifacts'/'opencv2.xcframework'/'ios-arm64'
        assert (staged/'libopencv2.a').read_bytes()==b'fixture'
        assert (staged/'Headers'/'opencv2'/'core.hpp').is_file()
        assert not (staged/'opencv2.framework').exists()
        assert (device/'Versions'/'A'/'opencv2').is_file()
        try: stage(framework,root/'staged')
        except ValueError: pass
        else: raise AssertionError('Overwrite allowed')
        libraries.pop()
        (framework/'Info.plist').write_bytes(plistlib.dumps({'AvailableLibraries':libraries}))
        try: stage(framework,root/'bad')
        except ValueError: pass
        else: raise AssertionError('Incomplete platform set accepted')
        assert not (root/'bad').exists()
    print('Passed external package layout, collision, recursive-copy and missing-slice checks (synthetic manifests only)')


if __name__=='__main__': main()
