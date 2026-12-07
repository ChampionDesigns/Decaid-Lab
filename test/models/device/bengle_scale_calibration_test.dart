import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/mmr_address.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/scale_calibration.dart';

import '../../helpers/fake_ble_transport.dart';

int _packed({
  required ScaleCalibrationStep step,
  ScaleCalibrationCell cell = ScaleCalibrationCell.none,
  ScaleCalibrationSubState subState = ScaleCalibrationSubState.settling,
  int secondsRemaining = 0,
  ScaleCalibrationStatus status = ScaleCalibrationStatus.none,
}) =>
    (step.wireValue << 24) |
    (cell.wireValue << 20) |
    (subState.wireValue << 16) |
    (secondsRemaining << 8) |
    status.wireValue;

void main() {
  group('Bengle scale calibration', () {
    late FakeBleTransport transport;
    late Bengle bengle;

    setUp(() async {
      transport = FakeBleTransport();
      bengle = Bengle(transport: transport);
      transport.queueOnConnectResponses(v13Model: 128);
      transport.queuePaletteHydrationResponses();
      await bengle.onConnect();
      transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
      await pumpEventQueue();
    });

    tearDown(() {
      transport.dispose();
    });

    group('ScaleCalibrationState.decode', () {
      test('decodes every packed field exactly as the firmware packs it', () {
        final state = ScaleCalibrationState.decode(
          _packed(
            step: ScaleCalibrationStep.calLatch,
            cell: ScaleCalibrationCell.a,
            subState: ScaleCalibrationSubState.averaging,
            secondsRemaining: 7,
            status: ScaleCalibrationStatus.notSettled,
          ),
        );
        expect(state.step, ScaleCalibrationStep.calLatch);
        expect(state.detectedCell, ScaleCalibrationCell.a);
        expect(state.subState, ScaleCalibrationSubState.averaging);
        expect(state.secondsRemaining, 7);
        expect(state.status, ScaleCalibrationStatus.notSettled);
        expect(state.isInProgress, isTrue);
        expect(state.isTerminal, isFalse);
      });

      test('decodes literal firmware words for both detected cells', () {
        final latchA = ScaleCalibrationState.decode(0x02100F03);
        expect(latchA.step, ScaleCalibrationStep.calLatch);
        expect(latchA.detectedCell, ScaleCalibrationCell.a);
        expect(latchA.subState, ScaleCalibrationSubState.settling);
        expect(latchA.secondsRemaining, 15);
        expect(latchA.status, ScaleCalibrationStatus.notSettled);

        final completeB = ScaleCalibrationState.decode(0x05220000);
        expect(completeB.step, ScaleCalibrationStep.complete);
        expect(completeB.detectedCell, ScaleCalibrationCell.b);
        expect(completeB.subState, ScaleCalibrationSubState.done);
        expect(completeB.status, ScaleCalibrationStatus.ok);

        final errorB = ScaleCalibrationState.decode(0x06230005);
        expect(errorB.step, ScaleCalibrationStep.error);
        expect(errorB.detectedCell, ScaleCalibrationCell.b);
        expect(errorB.subState, ScaleCalibrationSubState.error);
        expect(errorB.status, ScaleCalibrationStatus.badDelta);

        final retiredCommand = ScaleCalibrationState.decode(0x06030004);
        expect(retiredCommand.step, ScaleCalibrationStep.error);
        expect(retiredCommand.detectedCell, ScaleCalibrationCell.none);
        expect(retiredCommand.subState, ScaleCalibrationSubState.error);
        expect(retiredCommand.status, ScaleCalibrationStatus.badWeight);
        expect(retiredCommand.isTerminal, isTrue);
      });

      test('decodes idle/complete/error and cell B', () {
        final idle = ScaleCalibrationState.decode(0);
        expect(idle.step, ScaleCalibrationStep.idle);
        expect(idle.status, ScaleCalibrationStatus.ok);
        expect(idle.isInProgress, isFalse);
        expect(idle.isTerminal, isFalse);

        final complete = ScaleCalibrationState.decode(
          _packed(
            step: ScaleCalibrationStep.complete,
            cell: ScaleCalibrationCell.b,
            subState: ScaleCalibrationSubState.done,
            status: ScaleCalibrationStatus.ok,
          ),
        );
        expect(complete.step, ScaleCalibrationStep.complete);
        expect(complete.detectedCell, ScaleCalibrationCell.b);
        expect(complete.isTerminal, isTrue);

        final error = ScaleCalibrationState.decode(
          _packed(
            step: ScaleCalibrationStep.error,
            subState: ScaleCalibrationSubState.error,
            status: ScaleCalibrationStatus.noZero,
          ),
        );
        expect(error.step, ScaleCalibrationStep.error);
        expect(error.status, ScaleCalibrationStatus.noZero);
        expect(error.isTerminal, isTrue);
      });
    });

    group('startScaleCalibration', () {
      test(
        'latch writes weight x10 then cmd, accepts on step change',
        () async {
          transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
            _packed(
              step: ScaleCalibrationStep.complete,
              subState: ScaleCalibrationSubState.done,
              status: ScaleCalibrationStatus.ok,
            ), // before
            _packed(
              step: ScaleCalibrationStep.calLatch,
              secondsRemaining: 15,
            ), // after
          ]);
          transport.writes.clear();

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.latch,
            weightGrams: 45.5,
          );

          expect(result, ScaleCalibrationStartResult.accepted);

          final mmrWrites = transport.writes.where(
            (w) => w.characteristicUUID == Endpoint.writeToMMR.uuid,
          );
          expect(mmrWrites.length, 2);

          final weightAddr = ByteData(4)
            ..setInt32(0, BengleMmr.scaleCalWeight.address, Endian.big);
          final weightFrame = mmrWrites.first;
          expect(weightFrame.data[1], weightAddr.getUint8(1));
          expect(weightFrame.data[2], weightAddr.getUint8(2));
          expect(weightFrame.data[3], weightAddr.getUint8(3));
          final weightPayload = ByteData.sublistView(weightFrame.data, 4, 8);
          expect(weightPayload.getUint32(0, Endian.little), 455);

          final cmdAddr = ByteData(4)
            ..setInt32(0, BengleMmr.scaleCalCmd.address, Endian.big);
          final cmdFrame = mmrWrites.last;
          expect(cmdFrame.data[1], cmdAddr.getUint8(1));
          expect(cmdFrame.data[2], cmdAddr.getUint8(2));
          expect(cmdFrame.data[3], cmdAddr.getUint8(3));
          final cmdPayload = ByteData.sublistView(cmdFrame.data, 4, 8);
          expect(cmdPayload.getUint32(0, Endian.little), 2);
        },
      );

      test(
        'reports rejected when the step never leaves its terminal value',
        () async {
          final terminal = _packed(
            step: ScaleCalibrationStep.complete,
            subState: ScaleCalibrationSubState.done,
            status: ScaleCalibrationStatus.ok,
          );
          transport.queueMmrResponseIntSequence(
            BengleMmr.scaleCalState,
            List.filled(40, terminal),
          );

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.zero,
          );
          expect(result, ScaleCalibrationStartResult.notStarted);
        },
      );

      test('abort is accepted even when already idle', () async {
        transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [0, 0]);

        final result = await bengle.startScaleCalibration(
          ScaleCalibrationCommand.abort,
        );
        expect(result, ScaleCalibrationStartResult.accepted);
      });

      test('latch clamps the reference weight to 1..10000 g', () async {
        transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
          0,
          2 << 24,
        ]);
        transport.writes.clear();

        await bengle.startScaleCalibration(
          ScaleCalibrationCommand.latch,
          weightGrams: 0.2,
        );

        final weightFrame = transport.writes.firstWhere(
          (w) => w.characteristicUUID == Endpoint.writeToMMR.uuid,
        );
        final payload = ByteData.sublistView(weightFrame.data, 4, 8);
        expect(payload.getUint32(0, Endian.little), 10);
      });

      test('serializes concurrent submissions (single flight)', () async {
        transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
          0, // zero before
          1 << 24, // zero after
          1 << 24, // latch before
          2 << 24, // latch after
        ]);

        final results = await Future.wait([
          bengle.startScaleCalibration(ScaleCalibrationCommand.zero),
          bengle.startScaleCalibration(
            ScaleCalibrationCommand.latch,
            weightGrams: 100,
          ),
        ]);
        expect(results, [
          ScaleCalibrationStartResult.accepted,
          ScaleCalibrationStartResult.accepted,
        ]);
      });

      group('firmware starts the step one loop later', () {
        final complete = _packed(
          step: ScaleCalibrationStep.complete,
          subState: ScaleCalibrationSubState.done,
          status: ScaleCalibrationStatus.none,
        );

        List<int> addressesOf(String uuid) => transport.writes
            .where((w) => w.characteristicUUID == uuid)
            .map((w) => (w.data[1] << 16) | (w.data[2] << 8) | w.data[3])
            .toList();

        int low24(MmrAddress a) => a.address & 0xFFFFFF;

        test('zero is accepted when the second read shows zeroing', () async {
          transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
            0,
            0,
            _packed(step: ScaleCalibrationStep.zeroing, secondsRemaining: 15),
          ]);
          transport.writes.clear();

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.zero,
          );

          expect(result, ScaleCalibrationStartResult.accepted);
          expect(addressesOf(Endpoint.writeToMMR.uuid), [
            low24(BengleMmr.scaleCalCmd),
          ]);
          expect(
            addressesOf(Endpoint.readFromMMR.uuid)
                .where((a) => a == low24(BengleMmr.scaleCalState))
                .length,
            3,
          );
        });

        test(
          'latch from complete with status none is accepted on calLatch',
          () async {
            transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
              complete,
              complete,
              _packed(
                step: ScaleCalibrationStep.calLatch,
                secondsRemaining: 15,
              ),
            ]);
            transport.writes.clear();

            final result = await bengle.startScaleCalibration(
              ScaleCalibrationCommand.latch,
              weightGrams: 200,
            );

            expect(result, ScaleCalibrationStartResult.accepted);
            expect(addressesOf(Endpoint.writeToMMR.uuid), [
              low24(BengleMmr.scaleCalWeight),
              low24(BengleMmr.scaleCalCmd),
            ]);
          },
        );

        test('a step that never changes is notStarted after a bounded wait '
            'that re-reads the state and writes the command once', () async {
          transport.queueMmrResponseIntSequence(
            BengleMmr.scaleCalState,
            List.filled(60, complete),
          );
          transport.writes.clear();
          final clock = Stopwatch()..start();

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.zero,
          );
          clock.stop();

          expect(result, ScaleCalibrationStartResult.notStarted);
          expect(
            clock.elapsed,
            greaterThanOrEqualTo(
              ScaleCalibrationCapability.scaleCalibrationStartWait,
            ),
          );
          expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
          expect(addressesOf(Endpoint.writeToMMR.uuid), [
            low24(BengleMmr.scaleCalCmd),
          ]);
          final stateReads = addressesOf(Endpoint.readFromMMR.uuid)
              .where((a) => a == low24(BengleMmr.scaleCalState))
              .length;
          expect(stateReads, greaterThan(2));
          expect(stateReads, lessThanOrEqualTo(18));
        });

        test('abort is accepted when a later read shows idle', () async {
          final zeroing = _packed(
            step: ScaleCalibrationStep.zeroing,
            secondsRemaining: 9,
          );
          transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
            zeroing,
            zeroing,
            0,
          ]);

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.abort,
          );

          expect(result, ScaleCalibrationStartResult.accepted);
        });

        for (final (label, stateByte) in [
          ('sleeping', 0x00),
          ('espresso', 0x04),
          ('busy', 0x03),
        ]) {
          test('a start while $label is notReady and writes nothing', () async {
            transport.emitNotification(Endpoint.stateInfo, [stateByte, 0]);
            await pumpEventQueue();
            transport.writes.clear();

            for (final command in [
              ScaleCalibrationCommand.zero,
              ScaleCalibrationCommand.latch,
            ]) {
              final result = await bengle.startScaleCalibration(
                command,
                weightGrams: 200,
              );
              expect(result, ScaleCalibrationStartResult.notReady);
            }
            expect(addressesOf(Endpoint.writeToMMR.uuid), isEmpty);
          });
        }

        test('abort that never reaches idle is notStarted', () async {
          transport.queueMmrResponseIntSequence(
            BengleMmr.scaleCalState,
            List.filled(
              60,
              _packed(step: ScaleCalibrationStep.zeroing, secondsRemaining: 9),
            ),
          );
          transport.writes.clear();

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.abort,
          );

          expect(result, ScaleCalibrationStartResult.notStarted);
          expect(addressesOf(Endpoint.writeToMMR.uuid), [
            low24(BengleMmr.scaleCalCmd),
          ]);
        });

        test('abort while sleeping still writes the abort', () async {
          transport.emitNotification(Endpoint.stateInfo, [0x00, 0]);
          await pumpEventQueue();
          transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
            0,
            0,
          ]);
          transport.writes.clear();

          final result = await bengle.startScaleCalibration(
            ScaleCalibrationCommand.abort,
          );

          expect(result, ScaleCalibrationStartResult.accepted);
          expect(addressesOf(Endpoint.writeToMMR.uuid), [
            low24(BengleMmr.scaleCalCmd),
          ]);
        });
      });
    });

    group('getScaleCalibrationState', () {
      test('reads and decodes the packed register from the wire', () async {
        final packed = _packed(
          step: ScaleCalibrationStep.zeroing,
          secondsRemaining: 12,
        );
        transport.queueMmrResponseInt(BengleMmr.scaleCalState, packed);

        final state = await bengle.getScaleCalibrationState();
        expect(state.step, ScaleCalibrationStep.zeroing);
        expect(state.secondsRemaining, 12);
      });
    });
  });
}
