import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'src/rust/api/batteries.dart' as rust;
import 'src/rust/core/batteries.dart';

enum BatteryKind { device, laptop, headphones, mouse, keyboard, accessory }

enum ChargeState { charging, discharging, idle, unknown }

class Battery {
  const Battery(
    this.name,
    this.kind,
    this.percent, {
    this.state = ChargeState.unknown,
    this.remainingMinutes,
  });

  final String name;
  final BatteryKind kind;
  final int percent;
  final ChargeState state;
  final int? remainingMinutes;

  String? get status {
    if (state == ChargeState.charging) return 'Charging';
    final minutes = remainingMinutes;
    if (minutes == null) return null;
    return '${minutes ~/ 60}h ${(minutes % 60).toString().padLeft(2, '0')}m left';
  }
}

Future<String> _read(String executable, List<String> arguments) async {
  try {
    final result = await Process.run(executable, arguments);
    if (result.exitCode == 0) return result.stdout as String;
  } on ProcessException {
    // Each source is optional.
  } on FormatException {
    // Ignore undecodable output.
  }
  return '';
}

Future<List<Battery>> readAndroidBattery() async {
  const channel = MethodChannel('spaceman/storage');
  try {
    final data = await channel.invokeMapMethod<String, Object?>('battery');
    if (data case {'percent': int level, 'charging': bool charging}
        when level >= 0 && level <= 100) {
      return [
        Battery(
          'This device',
          BatteryKind.device,
          level,
          state: charging ? ChargeState.charging : ChargeState.discharging,
        ),
      ];
    }
  } on MissingPluginException {
    return const [];
  } on PlatformException {
    return const [];
  }
  return const [];
}

/// Windows: the PC's own battery, connected Bluetooth accessories, and
/// dongle accessories whose protocol the Rust core knows.
Future<List<Battery>> readWindowsBatteries() async {
  try {
    return [for (final b in await rust.deviceBatteries()) fromDevice(b)];
  } on Object {
    return const [];
  }
}

Battery fromDevice(DeviceBattery device) => Battery(
  device.name,
  switch (device.kind) {
    DeviceKind.laptop => BatteryKind.laptop,
    DeviceKind.mouse => BatteryKind.mouse,
    DeviceKind.keyboard => BatteryKind.keyboard,
    DeviceKind.headphones => BatteryKind.headphones,
    DeviceKind.accessory => BatteryKind.accessory,
  },
  device.percent,
  state: switch (device.charging) {
    true => ChargeState.charging,
    false => ChargeState.discharging,
    null => ChargeState.unknown,
  },
  remainingMinutes: device.remainingMinutes,
);

Future<List<Battery>> readBatteries() async {
  if (Platform.isAndroid) return readAndroidBattery();
  if (Platform.isWindows) return readWindowsBatteries();
  if (!Platform.isMacOS) return const [];
  final output = await Future.wait([
    _read('/usr/bin/pmset', ['-g', 'accps']),
    _read('/usr/sbin/system_profiler', [
      'SPBluetoothDataType',
      '-json',
      '-timeout',
      '8',
    ]),
    _read('/usr/sbin/ioreg', ['-r', '-d', '1', '-k', 'BatteryPercent', '-l']),
  ]);
  return parseBatteries(output[0], output[1], output[2]);
}

int? _percent(Object? value) {
  final level = int.tryParse('$value'.replaceAll('%', '').trim());
  return level != null && level >= 0 && level <= 100 ? level : null;
}

Battery? _laptop(String power) {
  final match = RegExp(r'InternalBattery[^\n]*?([0-9]+)%;\s*([^;\n]+);([^\n]*)')
      .firstMatch(power);
  if (match == null) return null;
  final level = _percent(match[1]);
  if (level == null) return null;
  final state = switch (match[2]) {
    'charging' => ChargeState.charging,
    'discharging' => ChargeState.discharging,
    _ => ChargeState.idle,
  };
  final time = RegExp(r'(\d+):(\d{2}) remaining').firstMatch(match[3]!);
  int? minutes;
  if (state != ChargeState.idle && time != null) {
    final hours = int.tryParse(time[1]!);
    final part = int.parse(time[2]!);
    if (hours != null && hours <= 24 && part < 60 && hours + part > 0) {
      minutes = hours * 60 + part;
    }
  }
  return Battery(
    'MacBook',
    BatteryKind.laptop,
    level,
    state: state,
    remainingMinutes: minutes,
  );
}

String _address(String address) => address.replaceAll('-', ':').toLowerCase();

// Some mice only expose a percentage in the HID registry. Match those
// readings to connected devices so old pairings never appear.
Map<String, int> _hidLevels(String registry) {
  final levels = <String, int>{};
  for (final entry in registry.split('+-o ')) {
    final address = RegExp(
      r'"(?:DeviceAddress|SerialNumber)" = "([a-fA-F0-9:-]+)"',
    ).firstMatch(entry);
    final level = _percent(
      RegExp(r'"BatteryPercent" = (\d+)').firstMatch(entry)?[1],
    );
    if (address != null && level != null) levels[_address(address[1]!)] = level;
  }
  return levels;
}

BatteryKind _kind(String type) => switch (type.toLowerCase()) {
  'mouse' => BatteryKind.mouse,
  'keyboard' => BatteryKind.keyboard,
  'headset' || 'headphones' || 'earbuds' => BatteryKind.headphones,
  _ => BatteryKind.accessory,
};

// pmset reports some headsets that have no level in system_profiler.
Map<String, int> _accessories(String power) {
  final levels = <String, int>{};
  final pattern = RegExp(
    r'^\s*-(.+?) \(id=\d+\)\s+(\d+)%;.*present: true',
    multiLine: true,
  );
  for (final match in pattern.allMatches(power)) {
    final name = match[1]!;
    final level = _percent(match[2]);
    if (!name.startsWith('InternalBattery') && level != null) {
      levels[name] = level;
    }
  }
  return levels;
}

Iterable<MapEntry<String, Map>> _connected(String bluetooth) sync* {
  final Object? data;
  try {
    data = jsonDecode(bluetooth);
  } on FormatException {
    return;
  }
  if (data case {'SPBluetoothDataType': List controllers}) {
    for (final controller in controllers) {
      if (controller case {'device_connected': List devices}) {
        for (final device in devices.whereType<Map<String, dynamic>>()) {
          for (final entry in device.entries) {
            if (entry.value case Map info) yield MapEntry(entry.key, info);
          }
        }
      }
    }
  }
}

List<Battery> parseBatteries(String power, String bluetooth, String registry) {
  final batteries = [?_laptop(power)];
  final hid = _hidLevels(registry);
  final accessories = _accessories(power);
  for (final entry in _connected(bluetooth)) {
    final name = entry.key;
    final info = entry.value;
    final reported = accessories.remove(name);
    final parts = <Battery>[];
    for (final part in ['Left', 'Right', 'Case']) {
      final level = _percent(info['device_batteryLevel$part']);
      if (level != null) {
        parts.add(Battery('$name · $part', BatteryKind.headphones, level));
      }
    }
    if (parts.isNotEmpty) {
      batteries.addAll(parts);
      continue;
    }
    final level =
        reported ??
        _percent(info['device_batteryLevelMain']) ??
        hid[_address('${info['device_address']}')];
    if (level != null) {
      batteries.add(Battery(name, _kind('${info['device_minorType']}'), level));
    }
  }
  for (final entry in accessories.entries) {
    batteries.add(Battery(entry.key, BatteryKind.accessory, entry.value));
  }
  return batteries;
}
