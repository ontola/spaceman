import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spaceman/batteries.dart';
import 'package:spaceman/src/rust/core/batteries.dart';
import 'package:spaceman/widgets/sidebar.dart';

void main() {
  testWidgets('Android accepts zero battery and omits unavailable levels', (
    tester,
  ) async {
    const channel = MethodChannel('spaceman/storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    var percent = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'battery');
      return {'percent': percent, 'charging': true};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final battery = (await readAndroidBattery()).single;
    expect(battery.percent, 0);
    expect(battery.status, 'Charging');
    percent = -1;
    expect(await readAndroidBattery(), isEmpty);
  });

  test('matches a headset whose level is only available in pmset', () {
    const power = ' -WH-1000XM3 (id=123) 50%; discharging present: true';
    const bluetooth =
        '{"SPBluetoothDataType":[{"device_connected":[{"WH-1000XM3":{"device_minorType":"Headset"}}]}]}';
    final headset = parseBatteries(power, bluetooth, '').single;
    expect(headset.kind, BatteryKind.headphones);
    expect(headset.percent, 50);
    expect(parseBatteries(power, '', '').single.percent, 50);
  });

  test('keeps laptop time even without Bluetooth data', () {
    final battery = parseBatteries(
      '-InternalBattery-0 (id=123) 58%; discharging; 3:05 remaining present: true',
      '',
      '',
    ).single;
    expect(battery.percent, 58);
    expect(battery.status, '3h 05m left');
    expect(
      parseBatteries(
        '-InternalBattery-0 82%; charging; 0:20 remaining',
        '',
        '',
      ).single.status,
      'Charging',
    );
  });

  test(
    'shows connected devices with valid levels and matches HID by address',
    () {
      final levels = parseBatteries(
        '',
        '''
    {"SPBluetoothDataType":[{
      "device_connected":[
        {"Buds":{"device_batteryLevelLeft":"0%", "device_batteryLevelRight":"71%", "device_batteryLevelCase":"95%"}},
        {"Mouse":{"device_address":"AB-CD-00-11-22-33", "device_minorType":"Mouse"}},
        {"Studio":{"device_batteryLevelMain":"55%", "device_minorType":"Headset"}},
        {"Unknown":{"device_batteryLevelMain":"255%"}}
      ],
      "device_not_connected":[{"Old":{"device_batteryLevelMain":"78%"}}]
    }]}
    ''',
        '''
    +-o Mouse
      "DeviceAddress" = "ab:cd:00:11:22:33"
      "BatteryPercent" = 47
    ''',
      );
      expect(levels.map((b) => b.percent), [0, 71, 95, 47, 55]);
      expect(levels[0].name, 'Buds · Left');
      expect(levels[3].kind, BatteryKind.mouse);
      expect(levels.last.kind, BatteryKind.headphones);
    },
  );

  testWidgets('fits sidebar width and hides an empty section', (tester) async {
    Widget section(List<Battery> levels) => MaterialApp(
      home: Material(
        child: Center(
          child: SizedBox(
            width: Sidebar.width - 20,
            child: BatterySection(levels: levels),
          ),
        ),
      ),
    );
    await tester.pumpWidget(
      section(const [
        Battery(
          'MacBook',
          BatteryKind.laptop,
          100,
          state: ChargeState.discharging,
          remainingMinutes: 765,
        ),
        Battery(
          'Headphones with a very long device name',
          BatteryKind.headphones,
          9,
        ),
      ]),
    );
    expect(find.text('BATTERIES'), findsOneWidget);
    expect(find.text('9%'), findsOneWidget);
    expect(find.text('12h 45m left'), findsOneWidget);
    await tester.pumpWidget(section([]));
    expect(find.text('BATTERIES'), findsNothing);
  });

  test('Windows readings keep kind and charge state', () {
    final mouse = fromDevice(
      const DeviceBattery(
        name: 'Cooler Master MM712',
        kind: DeviceKind.mouse,
        percent: 52,
        charging: false,
      ),
    );
    expect(mouse.kind, BatteryKind.mouse);
    expect(mouse.percent, 52);
    expect(mouse.state, ChargeState.discharging);
    final pad = fromDevice(
      const DeviceBattery(
        name: 'Xbox Wireless Controller',
        kind: DeviceKind.accessory,
        percent: 90,
      ),
    );
    expect(pad.state, ChargeState.unknown);
    expect(pad.status, isNull);
    final pc = fromDevice(
      const DeviceBattery(
        name: 'This PC',
        kind: DeviceKind.laptop,
        percent: 80,
        charging: false,
        remainingMinutes: 95,
      ),
    );
    expect(pc.status, '1h 35m left');
  });
}
