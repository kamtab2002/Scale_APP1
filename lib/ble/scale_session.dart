import 'dart:async';
import 'dart:math';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../data/models.dart';
import 'bf720_protocol.dart';

class ScaleException implements Exception {
  ScaleException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// One connection to the scale: connect, authenticate the user (UDS consent),
/// sync user data, receive measurements until the scale disconnects.
class ScaleSession {
  ScaleSession({
    required this.device,
    required this.onLog,
    required this.onReading,
  });

  final BluetoothDevice device;
  final void Function(String message) onLog;
  final void Function(ScaleReading reading) onReading;

  final List<StreamSubscription<dynamic>> _subs = [];
  final Completer<void> _disconnected = Completer<void>();
  Completer<UcpResponse>? _ucpWaiter;
  Completer<void>? _userListDone;
  final List<ScaleUserEntry> _userEntries = [];
  int? _activeSlot;
  bool _closed = false;

  BluetoothCharacteristic? _weight;
  BluetoothCharacteristic? _bodyComp;
  BluetoothCharacteristic? _ucp;
  BluetoothCharacteristic? _battery;
  BluetoothCharacteristic? _time;
  BluetoothCharacteristic? _dob;
  BluetoothCharacteristic? _gender;
  BluetoothCharacteristic? _height;
  BluetoothCharacteristic? _dbIncrement;
  BluetoothCharacteristic? _userList;
  BluetoothCharacteristic? _initials;
  BluetoothCharacteristic? _activity;
  BluetoothCharacteristic? _takeMeasurement;

  // ---- Public API ---------------------------------------------------------

  /// Measure / sync for [p]. Registers a new user on the scale if the profile
  /// is not linked yet. [save] is called whenever the profile changes.
  Future<void> measure(Profile p, Future<void> Function(Profile) save) async {
    await _connectAndSetup();

    var writeUser = p.needsSync;
    if (p.slot == null || p.consent == null) {
      final code = Random().nextInt(10000);
      onLog('ثبت کاربر جدید روی ترازو...');
      final r = await _ucpCall(Bf720.registerUser(code));
      if (r.result != UcpResult.success || r.params.isEmpty) {
        if (r.result == UcpResult.operationFailed) {
          throw ScaleException(
              'حافظه‌ی کاربران ترازو پر است (حداکثر ۸ کاربر). یک کاربر را از روی ترازو حذف کنید.');
        }
        throw ScaleException('ثبت کاربر ناموفق بود (کد خطا ${r.result}).');
      }
      p.slot = r.params[0];
      p.consent = code;
      await save(p);
      writeUser = true;
      onLog('کاربر در حافظه‌ی شماره‌ی ${p.slot} ثبت شد. کد ۴ رقمی: '
          '${code.toString().padLeft(4, '0')}');
    }

    _activeSlot = p.slot;
    onLog('تأیید کاربر (حافظه‌ی ${p.slot})...');
    final r = await _ucpCall(Bf720.consent(p.slot!, p.consent!));
    if (r.result == UcpResult.userNotAuthorized) {
      throw ScaleException(
          'کد ۴ رقمی برای حافظه‌ی ${p.slot} اشتباه است. پروفایل را ویرایش و کد را اصلاح کنید.');
    }
    if (r.result != UcpResult.success) {
      throw ScaleException('تأیید کاربر ناموفق بود (کد خطا ${r.result}).');
    }

    if (writeUser) {
      onLog('ارسال قد، تاریخ تولد، جنسیت و سطح فعالیت به ترازو...');
      await _writeUserData(p);
      p.needsSync = false;
      await save(p);
    }

    final take = _takeMeasurement;
    if (take != null) await take.write([0x00]);

    onLog('آماده است. با پای برهنه روی ترازو بایستید.\n'
        'اندازه‌گیری‌های ذخیره‌شده‌ی قبلی هم خودکار منتقل می‌شوند.');

    await _disconnected.future.timeout(const Duration(minutes: 3), onTimeout: () {});
    await close();
  }

  /// Read the list of users stored on the scale (no consent needed).
  Future<List<ScaleUserEntry>> listUsers() async {
    await _connectAndSetup();
    final c = _userList;
    if (c == null) throw ScaleException('ترازو لیست کاربران را پشتیبانی نمی‌کند.');
    _userEntries.clear();
    final done = Completer<void>();
    _userListDone = done;
    await c.write([0x00]);
    await done.future.timeout(const Duration(seconds: 10), onTimeout: () {});
    await close();
    return List.of(_userEntries);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    try {
      await device.disconnect();
    } catch (_) {}
  }

  // ---- Internals ----------------------------------------------------------

  Future<void> _connectAndSetup() async {
    onLog('در حال اتصال به ${device.platformName.isEmpty ? device.remoteId.str : device.platformName}...');
    await device.connect(license: License.nonprofit, timeout: const Duration(seconds: 20));
    _subs.add(device.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected && !_disconnected.isCompleted) {
        _disconnected.complete();
        onLog('ارتباط با ترازو قطع شد.');
      }
    }));

    onLog('خواندن سرویس‌ها...');
    final services = await device.discoverServices();
    BluetoothCharacteristic? find(String svc, String chr) {
      for (final s in services) {
        if (normUuid(s.uuid.toString()) != svc) continue;
        for (final c in s.characteristics) {
          if (normUuid(c.uuid.toString()) == chr) return c;
        }
      }
      return null;
    }

    _weight = find(Uuids.weightScaleService, Uuids.weightMeasurement);
    _bodyComp = find(Uuids.bodyCompService, Uuids.bodyCompMeasurement);
    _ucp = find(Uuids.userDataService, Uuids.userControlPoint);
    _dob = find(Uuids.userDataService, Uuids.dateOfBirth);
    _gender = find(Uuids.userDataService, Uuids.gender);
    _height = find(Uuids.userDataService, Uuids.height);
    _dbIncrement = find(Uuids.userDataService, Uuids.databaseChangeIncrement);
    _time = find(Uuids.currentTimeService, Uuids.currentTime);
    _battery = find(Uuids.batteryService, Uuids.batteryLevel);
    _userList = find(Uuids.beurerService, Uuids.beurerUserList);
    _initials = find(Uuids.beurerService, Uuids.beurerInitials);
    _activity = find(Uuids.beurerService, Uuids.beurerActivity);
    _takeMeasurement = find(Uuids.beurerService, Uuids.beurerTakeMeasurement);

    if (_weight == null || _ucp == null) {
      throw ScaleException('این دستگاه سرویس‌های ترازوی BF 720 را ندارد.');
    }

    await _listen(_weight, (v) => _handleReading(Bf720.parseWeight(v)));
    await _listen(_bodyComp, (v) => _handleReading(Bf720.parseBodyComposition(v)));
    await _listen(_ucp, _handleUcp);
    await _listen(_userList, _handleUserList);

    final bat = _battery;
    if (bat != null) {
      try {
        final v = await bat.read();
        if (v.isNotEmpty) onLog('باتری ترازو: ${v[0]}٪');
      } catch (_) {}
    }

    final t = _time;
    if (t != null) {
      try {
        await t.write(Bf720.currentTime(DateTime.now()));
      } catch (_) {
        onLog('تنظیم ساعت ترازو انجام نشد (مهم نیست).');
      }
    }
  }

  Future<void> _listen(BluetoothCharacteristic? c, void Function(List<int>) handler) async {
    if (c == null) return;
    _subs.add(c.onValueReceived.listen(handler));
    await c.setNotifyValue(true);
  }

  Future<UcpResponse> _ucpCall(List<int> payload) async {
    final c = _ucp;
    if (c == null) throw ScaleException('سرویس کاربران ترازو پیدا نشد.');
    final waiter = Completer<UcpResponse>();
    _ucpWaiter = waiter;
    await c.write(payload);
    return waiter.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw ScaleException('ترازو جواب نداد. دوباره تلاش کنید.'),
    );
  }

  void _handleUcp(List<int> v) {
    final r = UcpResponse.parse(v);
    final w = _ucpWaiter;
    if (r != null && w != null && !w.isCompleted) w.complete(r);
  }

  void _handleUserList(List<int> v) {
    final p = Bf720.parseUserList(v);
    if (p == null) return;
    final e = p.entry;
    if (p.status == UserListStatus.entry && e != null) {
      _userEntries.add(e);
    } else {
      final d = _userListDone;
      if (d != null && !d.isCompleted) d.complete();
    }
  }

  void _handleReading(ScaleReading? r) {
    if (r == null) return;
    final idx = r.userIndex;
    if (idx != null && _activeSlot != null && idx != _activeSlot) return;
    onReading(r);
  }

  Future<void> _writeUserData(Profile p) async {
    Future<void> w(BluetoothCharacteristic? c, List<int> v) async {
      if (c != null) await c.write(v);
    }

    await w(_dob, Bf720.dateOfBirth(p.birthYear, p.birthMonth, p.birthDay));
    await w(_gender, [p.male ? 0 : 1]);
    await w(_height, Bf720.height(p.heightCm));
    await w(_activity, [p.activity.clamp(1, 5).toInt()]);
    await w(_initials, Bf720.initials(p.initials));

    // Tell the scale that the user data changed.
    final inc = _dbIncrement;
    if (inc != null) {
      var next = 1;
      try {
        final cur = await inc.read();
        if (cur.length >= 4) next = Bf720.u32(cur, 0) + 1;
      } catch (_) {}
      await inc.write(Bf720.u32Bytes(next));
    }
  }
}
