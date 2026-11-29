import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../ble/bf720_protocol.dart';
import '../ble/scale_session.dart';
import '../data/models.dart';
import '../data/store.dart';
import '../util/jalali.dart';
import 'home_page.dart';

/// Scans for the scale, connects and either measures for [profile] or lists
/// the users stored on the scale.
class SyncPage extends StatefulWidget {
  const SyncPage({super.key, required Profile this.profile});
  const SyncPage.listUsers({super.key}) : profile = null;

  final Profile? profile;

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _LogLine {
  _LogLine(this.text, {this.error = false});
  final String text;
  final bool error;
}

class _SyncPageState extends State<SyncPage> {
  final List<_LogLine> _log = [];
  final Map<String, ScanResult> _found = {};
  StreamSubscription<List<ScanResult>>? _scanSub;
  ScaleSession? _session;
  bool _scanning = false;
  bool _busy = false;
  bool _done = false;
  Measurement? _latest;
  List<ScaleUserEntry>? _users;
  int _received = 0;

  @override
  void initState() {
    super.initState();
    _startScan();
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    FlutterBluePlus.stopScan();
    _session?.close();
    super.dispose();
  }

  void _add(String s, {bool error = false}) {
    if (!mounted) return;
    setState(() => _log.add(_LogLine(s, error: error)));
  }

  static bool _looksLikeScale(ScanResult r) {
    final name = (r.advertisementData.advName.isNotEmpty
            ? r.advertisementData.advName
            : r.device.platformName)
        .toUpperCase()
        .replaceAll(' ', '');
    if (name.contains('BF720') || name.contains('BF105')) return true;
    final svcs = r.advertisementData.serviceUuids.map((g) => normUuid(g.toString()));
    return svcs.contains(Uuids.weightScaleService) ||
        svcs.contains(Uuids.bodyCompService) ||
        svcs.contains(Uuids.userDataService);
  }

  Future<void> _startScan() async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        _add('این گوشی بلوتوث کم‌مصرف (BLE) ندارد.', error: true);
        return;
      }
      if (Platform.isAndroid && FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        try {
          await FlutterBluePlus.turnOn();
        } catch (_) {}
      }
      await FlutterBluePlus.adapterState
          .where((s) => s == BluetoothAdapterState.on)
          .first
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      _add('بلوتوث خاموش است. آن را روشن کنید و دوباره امتحان کنید.', error: true);
      return;
    }

    _found.clear();
    setState(() => _scanning = true);
    _add('در حال جستجوی ترازو... اگر پیدا نشد یک لحظه روی ترازو بایستید تا روشن شود.');
    final last = Store.lastDeviceId;
    _scanSub = FlutterBluePlus.onScanResults.listen((results) {
      for (final r in results) {
        if (!_looksLikeScale(r)) continue;
        _found[r.device.remoteId.str] = r;
        if (r.device.remoteId.str == last && !_busy) {
          _connect(r.device);
          return;
        }
      }
      if (mounted) setState(() {});
    });
    try {
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 20));
      await FlutterBluePlus.isScanning.where((s) => s == false).first;
    } catch (e) {
      _add('خطا در جستجو: $e', error: true);
    }
    if (!mounted) return;
    setState(() => _scanning = false);
    if (_found.isEmpty && !_busy) {
      _add('ترازویی پیدا نشد. روی ترازو بایستید و «جستجوی دوباره» را بزنید.', error: true);
    }
  }

  Future<void> _connect(BluetoothDevice d) async {
    if (_busy) return;
    _busy = true;
    await _scanSub?.cancel();
    await FlutterBluePlus.stopScan();
    if (!mounted) return;
    setState(() => _scanning = false);

    final session = ScaleSession(device: d, onLog: _add, onReading: _onReading);
    _session = session;
    try {
      await Store.setLastDevice(d.remoteId.str);
      final p = widget.profile;
      if (p == null) {
        final users = await session.listUsers();
        if (mounted) setState(() => _users = users);
        _add(users.isEmpty ? 'هیچ کاربری روی ترازو نیست.' : '${users.length} کاربر پیدا شد.');
      } else {
        await session.measure(p, Store.saveProfile);
        _add(_received == 0
            ? 'اندازه‌گیری جدیدی دریافت نشد.'
            : 'تمام شد. $_received بسته‌ی داده دریافت و ذخیره شد.');
      }
    } catch (e) {
      _add(e is ScaleException ? e.message : 'خطا: $e', error: true);
      await session.close();
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _done = true;
    });
  }

  Future<void> _onReading(ScaleReading r) async {
    final p = widget.profile;
    if (p == null) return;
    _received++;
    final merged = await Store.upsert(p.id, Measurement.fromReading(r));
    if (!mounted) return;
    setState(() => _latest = merged);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(p == null ? 'کاربران روی ترازو' : 'اندازه‌گیری — ${p.name}'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (_scanning || _busy) const LinearProgressIndicator(),
          for (final l in _log)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Text(
                faDigits(l.text),
                style: TextStyle(color: l.error ? scheme.error : null),
              ),
            ),
          if (!_busy && !_done && _found.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text('ترازوی خود را انتخاب کنید:'),
            for (final r in _found.values)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.monitor_weight_outlined),
                  title: Text(r.advertisementData.advName.isNotEmpty
                      ? r.advertisementData.advName
                      : (r.device.platformName.isEmpty ? 'ترازو' : r.device.platformName)),
                  subtitle: Text(r.device.remoteId.str, textDirection: TextDirection.ltr),
                  trailing: Text('${r.rssi} dBm', textDirection: TextDirection.ltr),
                  onTap: () => _connect(r.device),
                ),
              ),
          ],
          if (_latest != null && p != null) ...[
            const SizedBox(height: 16),
            Text('نتیجه', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            MetricGrid(m: _latest!, profile: p),
          ],
          if (_users != null)
            for (final u in _users!)
              Card(
                child: ListTile(
                  leading: CircleAvatar(child: Text(faDigits('${u.index}'))),
                  title: Text('P-${u.index.toString().padLeft(2, '0')}   ${u.initials}',
                      textDirection: TextDirection.ltr),
                  subtitle: Text(faDigits('قد ${u.heightCm}، ${u.male ? 'مرد' : 'زن'}، '
                      'تولد ${_birth(u)}، فعالیت ${u.activity}')),
                ),
              ),
          const SizedBox(height: 16),
          if (!_scanning && !_busy)
            Row(
              children: [
                if (!_done || _found.isEmpty)
                  OutlinedButton.icon(
                    onPressed: () {
                      setState(() => _done = false);
                      _startScan();
                    },
                    icon: const Icon(Icons.refresh),
                    label: const Text('جستجوی دوباره'),
                  ),
                const Spacer(),
                FilledButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('بازگشت'),
                ),
              ],
            ),
          if (_busy && p != null)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: () => _session?.close(),
                child: const Text('پایان اتصال'),
              ),
            ),
        ],
      ),
    );
  }

  String _birth(ScaleUserEntry u) {
    if (u.birthYear == 0 || u.birthMonth == 0 || u.birthDay == 0) return '؟';
    final j = gregorianToJalali(u.birthYear, u.birthMonth, u.birthDay);
    return '${j[0]}/${j[1]}/${j[2]}';
  }
}
