import 'dart:typed_data';

import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';

import 'fake_ble_transport.dart';

const _open = 2;
const _complete = 3;
const _notComplete = 4;

class ProfileUploadRowTransport extends FakeBleTransport {
  final List<int> loseSlotsOnce = [];
  bool loseHeaderOnce = false;
  int? unansweredRowRead;
  bool servesRow = true;
  int uploads = 0;
  int rowReads = 0;

  int _count = 255;
  int _state = 1;
  int _steps = 0;
  final Set<int> _slots = {};

  List<int> get row =>
      servesRow ? [_count, _state, _slots.length, _steps] : [0, 0, 0, 0];

  List<int> get rowFrame => [
    4,
    BengleMmr.profileUpload.address >> 16 & 0xFF,
    BengleMmr.profileUpload.address >> 8 & 0xFF,
    BengleMmr.profileUpload.address & 0xFF,
    ...row,
    ...List.filled(12, 0),
  ];

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    if (characteristicUUID == Endpoint.headerWrite.uuid) _startUpload(data[1]);
    if (characteristicUUID == Endpoint.frameWrite.uuid) _takeFrame(data[0]);
    if (_isRowRead(characteristicUUID, data)) {
      rowReads++;
      if (rowReads != unansweredRowRead) {
        queueMmrResponseRaw(BengleMmr.profileUpload, row);
      } else {
        dropNextMmrResponses = 1;
      }
    }
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
  }

  bool _isRowRead(String uuid, Uint8List data) =>
      uuid == Endpoint.readFromMMR.uuid &&
      (data[1] << 16 | data[2] << 8 | data[3]) ==
          BengleMmr.profileUpload.address & 0xFFFFFF;

  void _startUpload(int steps) {
    if (loseHeaderOnce) {
      loseHeaderOnce = false;
      return;
    }
    uploads++;
    _steps = steps;
    _state = _open;
    _slots.clear();
  }

  void _takeFrame(int slot) {
    if (_state != _open) return;
    if (loseSlotsOnce.remove(slot)) return;
    _slots.add(slot);
    if (slot != _steps) return;
    final allSteps = Iterable<int>.generate(_steps).every(_slots.contains);
    _state = allSteps ? _complete : _notComplete;
    if (allSteps) _count = (_count + 1) % 256;
    if (servesRow) emitNotification(Endpoint.readFromMMR, rowFrame);
  }
}
