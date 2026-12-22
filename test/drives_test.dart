import 'package:flutter_test/flutter_test.dart';
import 'package:spaceman/drives.dart';

void main() {
  test('reads the mount points of disk images from hdiutil', () {
    const plist = '''
<plist version="1.0"><dict><key>images</key><array>
<dict><key>image-path</key><string>/Users/sam/Downloads/SpaceMan.dmg</string>
<key>system-entities</key><array>
<dict><key>content-hint</key><string>GUID_partition_scheme</string></dict>
<dict><key>content-hint</key><string>Apple_HFS</string>
<key>mount-point</key>
<string>/Volumes/SpaceMan</string></dict>
</array></dict>
<dict><key>system-entities</key><array>
<dict><key>mount-point</key><string>/Volumes/Tom &amp; Jerry</string></dict>
</array></dict>
</array></dict></plist>''';
    expect(diskImageMounts(plist), {
      '/Volumes/SpaceMan',
      '/Volumes/Tom & Jerry',
    });
    expect(diskImageMounts('<plist><dict></dict></plist>'), isEmpty);
  });
}
