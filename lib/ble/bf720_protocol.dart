// Beurer BF 720 Bluetooth protocol.
//
// The scale uses the standard Bluetooth SIG services (Weight Scale, Body
// Composition, User Data, Current Time, Battery) plus a small Beurer service
// (0xFFFF) for initials, activity level, the on-scale user list and the
// "take measurement" trigger. This file is pure Dart (no Flutter / BLE
// imports) so it can be unit tested.

String normUuid(String s) {
  final t = s.toLowerCase().trim();
  if (t.length == 4) return '0000$t-0000-1000-8000-00805f9b34fb';
  if (t.length == 8) return '$t-0000-1000-8000-00805f9b34fb';
  return t;
}

class Uuids {
  static final weightScaleService = normUuid('181d');
  static final weightMeasurement = normUuid('2a9d');

  static final bodyCompService = normUuid('181b');
  static final bodyCompMeasurement = normUuid('2a9c');

  static final userDataService = normUuid('181c');
  static final databaseChangeIncrement = normUuid('2a99');
  static final userControlPoint = normUuid('2a9f');
  static final dateOfBirth = normUuid('2a85');
  static final gender = normUuid('2a8c');
  static final height = normUuid('2a8e');

  static final currentTimeService = normUuid('1805');
  static final currentTime = normUuid('2a2b');

  static final batteryService = normUuid('180f');
  static final batteryLevel = normUuid('2a19');

  static final beurerService = normUuid('ffff');
  static final beurerUserList = normUuid('0001');
  static final beurerInitials = normUuid('0002');
  static final beurerActivity = normUuid('0004');
  static final beurerTakeMeasurement = normUuid('0006');
}

class UcpOp {
  static const registerNewUser = 0x01;
  static const consent = 0x02;
  static const response = 0x20;
}

class UcpResult {
  static const success = 0x01;
  static const opNotSupported = 0x02;
  static const invalidParameter = 0x03;
  static const operationFailed = 0x04;
  static const userNotAuthorized = 0x05;
}

class UcpResponse {
  UcpResponse(this.requestOp, this.result, this.params);
  final int requestOp;
  final int result;
  final List<int> params;

  static UcpResponse? parse(List<int> b) {
    if (b.length < 3 || b[0] != UcpOp.response) return null;
    return UcpResponse(b[1], b[2], b.sublist(3));
  }
}

/// One raw packet from the Weight Measurement or Body Composition
/// Measurement characteristic. Fields are null when not present.
class ScaleReading {
  DateTime? time;
  int? userIndex;
  double? weightKg;
  double? bmi;
  double? heightM;
  double? fatPct;
  double? bmrKcal;
  double? musclePct;
  double? muscleMassKg;
  double? fatFreeMassKg;
  double? softLeanKg;
  double? waterMassKg;
  double? impedanceOhm;

  @override
  String toString() =>
      'ScaleReading(time=$time user=$userIndex w=$weightKg bmi=$bmi fat=$fatPct '
      'bmr=$bmrKcal muscle=$musclePct/$muscleMassKg water=$waterMassKg '
      'softLean=$softLeanKg z=$impedanceOhm)';
}

/// An entry of the user list sent on the Beurer 0xFFFF/0x0001 characteristic.
class ScaleUserEntry {
  ScaleUserEntry({
    required this.index,
    required this.initials,
    required this.birthYear,
    required this.birthMonth,
    required this.birthDay,
    required this.heightCm,
    required this.male,
    required this.activity,
  });
  final int index;
  final String initials;
  final int birthYear;
  final int birthMonth;
  final int birthDay;
  final int heightCm;
  final bool male;
  final int activity;
}

enum UserListStatus { entry, complete, empty }

class UserListPacket {
  UserListPacket(this.status, [this.entry]);
  final UserListStatus status;
  final ScaleUserEntry? entry;
}

class Bf720 {
  static int u16(List<int> b, int o) => (b[o] & 0xff) | ((b[o + 1] & 0xff) << 8);

  static int u32(List<int> b, int o) =>
      (b[o] & 0xff) |
      ((b[o + 1] & 0xff) << 8) |
      ((b[o + 2] & 0xff) << 16) |
      ((b[o + 3] & 0xff) << 24);

  static List<int> u16Bytes(int v) => [v & 0xff, (v >> 8) & 0xff];

  static List<int> u32Bytes(int v) =>
      [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];

  static DateTime? _dateTime(List<int> b, int o) {
    final year = u16(b, o);
    final month = b[o + 2];
    final day = b[o + 3];
    if (year == 0 || month == 0 || day == 0 || month > 12 || day > 31) {
      return null;
    }
    return DateTime(year, month, day, b[o + 4], b[o + 5], b[o + 6]);
  }

  static double _mass(int raw, bool imperial) =>
      imperial ? raw * 0.01 * 0.45359237 : raw * 0.005;

  // ---- Builders -----------------------------------------------------------

  static List<int> currentTime(DateTime now) => [
        ...u16Bytes(now.year),
        now.month,
        now.day,
        now.hour,
        now.minute,
        now.second,
        now.weekday, // Dart: 1 = Monday … 7 = Sunday, same as Bluetooth
        0x00, // fractions256
        0x00, // adjust reason
      ];

  static List<int> registerUser(int consentCode) =>
      [UcpOp.registerNewUser, ...u16Bytes(consentCode)];

  static List<int> consent(int userIndex, int consentCode) =>
      [UcpOp.consent, userIndex & 0xff, ...u16Bytes(consentCode)];

  static List<int> dateOfBirth(int year, int month, int day) =>
      [...u16Bytes(year), month, day];

  static List<int> height(int cm) => u16Bytes(cm.clamp(0, 300).toInt());

  static List<int> initials(String s) {
    final clean = s.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '');
    final take = clean.length > 3 ? clean.substring(0, 3) : clean;
    return take.codeUnits;
  }

  // ---- Parsers ------------------------------------------------------------

  /// Weight Measurement (0x2A9D).
  static ScaleReading? parseWeight(List<int> b) {
    try {
      if (b.length < 3) return null;
      var o = 0;
      final flags = b[o];
      o += 1;
      final imperial = (flags & 0x01) != 0;
      final rawWeight = u16(b, o);
      o += 2;
      if (rawWeight == 0xffff) return null; // measurement unsuccessful
      final r = ScaleReading()..weightKg = _mass(rawWeight, imperial);
      if ((flags & 0x02) != 0) {
        r.time = _dateTime(b, o);
        o += 7;
      }
      if ((flags & 0x04) != 0) {
        r.userIndex = b[o];
        o += 1;
      }
      if ((flags & 0x08) != 0) {
        r.bmi = u16(b, o) * 0.1;
        o += 2;
        final h = u16(b, o);
        r.heightM = imperial ? h * 0.1 * 0.0254 : h * 0.001;
        o += 2;
      }
      return r;
    } on RangeError {
      return null;
    }
  }

  /// Body Composition Measurement (0x2A9C).
  static ScaleReading? parseBodyComposition(List<int> b) {
    try {
      if (b.length < 4) return null;
      var o = 0;
      final flags = u16(b, o);
      o += 2;
      final imperial = (flags & 0x0001) != 0;
      final r = ScaleReading();
      final rawFat = u16(b, o);
      o += 2;
      if (rawFat == 0xffff) return null; // measurement unsuccessful
      r.fatPct = rawFat * 0.1;

      if ((flags & 0x0002) != 0) {
        r.time = _dateTime(b, o);
        o += 7;
      }
      if ((flags & 0x0004) != 0) {
        r.userIndex = b[o];
        o += 1;
      }
      if ((flags & 0x0008) != 0) {
        r.bmrKcal = u16(b, o) / 4.1868; // value is in kJ
        o += 2;
      }
      if ((flags & 0x0010) != 0) {
        r.musclePct = u16(b, o) * 0.1;
        o += 2;
      }
      if ((flags & 0x0020) != 0) {
        r.muscleMassKg = _mass(u16(b, o), imperial);
        o += 2;
      }
      if ((flags & 0x0040) != 0) {
        r.fatFreeMassKg = _mass(u16(b, o), imperial);
        o += 2;
      }
      if ((flags & 0x0080) != 0) {
        r.softLeanKg = _mass(u16(b, o), imperial);
        o += 2;
      }
      if ((flags & 0x0100) != 0) {
        r.waterMassKg = _mass(u16(b, o), imperial);
        o += 2;
      }
      if ((flags & 0x0200) != 0) {
        r.impedanceOhm = u16(b, o) * 0.1;
        o += 2;
      }
      if ((flags & 0x0400) != 0) {
        r.weightKg = _mass(u16(b, o), imperial);
        o += 2;
      }
      if ((flags & 0x0800) != 0) {
        final h = u16(b, o);
        r.heightM = imperial ? h * 0.1 * 0.0254 : h * 0.001;
        o += 2;
      }
      return r;
    } on RangeError {
      return null;
    }
  }

  /// Beurer user list (0xFFFF / 0x0001), answered after writing 0x00.
  static UserListPacket? parseUserList(List<int> b) {
    if (b.isEmpty) return null;
    if (b[0] == 1) return UserListPacket(UserListStatus.complete);
    if (b[0] == 2) return UserListPacket(UserListStatus.empty);
    if (b.length < 12) return null;
    final raw = b.sublist(2, 5);
    final initials = raw.every((c) => c == 0xff)
        ? '---'
        : String.fromCharCodes(raw.where((c) => c >= 0x20 && c < 0x7f));
    return UserListPacket(
      UserListStatus.entry,
      ScaleUserEntry(
        index: b[1],
        initials: initials,
        birthYear: u16(b, 5),
        birthMonth: b[7],
        birthDay: b[8],
        heightCm: b[9],
        male: b[10] == 0,
        activity: b[11],
      ),
    );
  }
}
