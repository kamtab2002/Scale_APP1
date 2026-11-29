// Unit tests for the BF 720 protocol, measurement math and Jalali dates.
import 'package:bf720_app/ble/bf720_protocol.dart';
import 'package:bf720_app/data/models.dart';
import 'package:bf720_app/report/report_stats.dart';
import 'package:bf720_app/util/jalali.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Weight Measurement 0x2A9D', () {
    test('kg, timestamp, user, BMI+height', () {
      // flags 0x0E, 80.00 kg = 16000 * 0.005, 2026-11-29 08:30:15, user 1,
      // BMI 24.7, height 1.800 m
      final r = Bf720.parseWeight([
        0x0E, 0x80, 0x3E, //
        0xEA, 0x07, 11, 29, 8, 30, 15, //
        0x01, //
        0xF7, 0x00, 0x08, 0x07,
      ])!;
      expect(r.weightKg, closeTo(80.0, 1e-9));
      expect(r.time, DateTime(2026, 11, 29, 8, 30, 15));
      expect(r.userIndex, 1);
      expect(r.bmi, closeTo(24.7, 1e-9));
      expect(r.heightM, closeTo(1.8, 1e-9));
    });

    test('unsuccessful measurement is ignored', () {
      expect(Bf720.parseWeight([0x00, 0xFF, 0xFF]), isNull);
    });

    test('truncated packet does not throw', () {
      expect(Bf720.parseWeight([0x0E, 0x80, 0x3E, 0xEA]), isNull);
    });
  });

  group('Body Composition 0x2A9C', () {
    test('typical Beurer packet', () {
      // flags: timestamp | user | BMR | muscle% | soft lean | water | impedance
      const flags = 0x0002 | 0x0004 | 0x0008 | 0x0010 | 0x0080 | 0x0100 | 0x0200;
      final r = Bf720.parseBodyComposition([
        flags & 0xff, flags >> 8,
        0xFA, 0x00, // fat 25.0 %
        0xEA, 0x07, 11, 29, 8, 30, 15, // time
        0x01, // user
        ...Bf720.u16Bytes(7536), // BMR 7536 kJ = 1800 kcal
        ...Bf720.u16Bytes(400), // muscle 40.0 %
        ...Bf720.u16Bytes(11400), // soft lean 57.0 kg
        ...Bf720.u16Bytes(8800), // water 44.0 kg
        ...Bf720.u16Bytes(5000), // 500.0 ohm
      ])!;
      expect(r.fatPct, closeTo(25.0, 1e-9));
      expect(r.userIndex, 1);
      expect(r.bmrKcal, closeTo(1800, 0.5));
      expect(r.musclePct, closeTo(40.0, 1e-9));
      expect(r.softLeanKg, closeTo(57.0, 1e-9));
      expect(r.waterMassKg, closeTo(44.0, 1e-9));
      expect(r.impedanceOhm, closeTo(500.0, 1e-9));
      expect(r.weightKg, isNull);

      // Merge with the weight packet and check derived values.
      final m = Measurement.fromReading(r)
        ..mergeFrom(Measurement(time: r.time!)..weight = 80.0);
      expect(m.waterPct, closeTo(55.0, 1e-9));
      // LBM = 80 * 0.75 = 60, bone = 60 - 57 = 3
      expect(m.bone, closeTo(3.0, 1e-9));
      expect(m.bmi(180), closeTo(24.69, 0.01));
      expect(m.amr(3), closeTo(1800 * 1.55, 1));
    });
  });

  group('Builders', () {
    test('consent and register', () {
      expect(Bf720.consent(3, 1234), [0x02, 3, 0xD2, 0x04]);
      expect(Bf720.registerUser(9999), [0x01, 0x0F, 0x27]);
    });

    test('current time', () {
      // 2026-11-29 is a Sunday -> 7
      expect(Bf720.currentTime(DateTime(2026, 11, 29, 10, 5, 0)),
          [0xEA, 0x07, 11, 29, 10, 5, 0, 7, 0, 0]);
    });

    test('initials / height / dob', () {
      expect(String.fromCharCodes(Bf720.initials('al-i x')), 'ALI');
      expect(Bf720.height(180), [180, 0]);
      expect(Bf720.dateOfBirth(1990, 5, 17), [0xC6, 0x07, 5, 17]);
    });

    test('UCP response', () {
      final r = UcpResponse.parse([0x20, 0x01, 0x01, 0x04])!;
      expect(r.requestOp, UcpOp.registerNewUser);
      expect(r.result, UcpResult.success);
      expect(r.params, [4]);
      expect(UcpResponse.parse([0x01, 0x02]), isNull);
    });

    test('user list', () {
      final e = Bf720.parseUserList(
          [0x00, 0x02, 0x41, 0x4C, 0x49, 0xC6, 0x07, 5, 17, 180, 0, 3])!;
      expect(e.status, UserListStatus.entry);
      expect(e.entry!.index, 2);
      expect(e.entry!.initials, 'ALI');
      expect(e.entry!.birthYear, 1990);
      expect(e.entry!.male, isTrue);
      expect(Bf720.parseUserList([0x01])!.status, UserListStatus.complete);
      expect(Bf720.parseUserList([0x02])!.status, UserListStatus.empty);
    });
  });

  group('Jalali', () {
    test('known dates', () {
      expect(gregorianToJalali(2026, 3, 21), [1405, 1, 1]);
      expect(gregorianToJalali(2026, 11, 29), [1405, 9, 8]);
      expect(jalaliToGregorian(1357, 11, 22), [1979, 2, 11]);
    });

    test('round trip 1930..2090', () {
      var d = DateTime.utc(1930, 1, 1);
      final end = DateTime.utc(2090, 1, 1);
      while (d.isBefore(end)) {
        final j = gregorianToJalali(d.year, d.month, d.day);
        expect(jalaliToGregorian(j[0], j[1], j[2]), [d.year, d.month, d.day]);
        d = d.add(const Duration(days: 1));
      }
    });

    test('Persian digits', () {
      expect(faDigits('80.5 kg.'), '۸۰٫۵ kg.');
    });
  });

  group('Report', () {
    Measurement m(DateTime t, double w) => Measurement(time: t)..weight = w;

    test('filterRange is inclusive by day and sorted oldest first', () {
      final all = [
        m(DateTime(2026, 11, 30, 7), 79.0),
        m(DateTime(2026, 11, 20, 23, 59), 80.0),
        m(DateTime(2026, 11, 10, 0, 0), 81.0),
        m(DateTime(2026, 11, 9, 23, 59), 82.0),
      ];
      final r = filterRange(all, DateTime(2026, 11, 10, 15), DateTime(2026, 11, 20));
      expect(r.map((e) => e.weight), [81.0, 80.0]);
    });

    test('computeStat', () {
      final asc = [
        m(DateTime(2026, 11, 1), 82.0),
        Measurement(time: DateTime(2026, 11, 2)), // no weight
        m(DateTime(2026, 11, 3), 80.0),
        m(DateTime(2026, 11, 4), 81.0),
      ];
      final s = computeStat(asc, (e) => e.weight)!;
      expect(s.first, 82.0);
      expect(s.last, 81.0);
      expect(s.min, 80.0);
      expect(s.max, 82.0);
      expect(s.avg, closeTo(81.0, 1e-9));
      expect(s.change, -1.0);
      expect(s.count, 3);
      expect(computeStat(asc, (e) => e.fatPct), isNull);
    });
  });
}
