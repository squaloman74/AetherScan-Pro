import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aetherscan_pro/baseline_engine.dart';
import 'package:aetherscan_pro/k2_controller.dart';
import 'package:aetherscan_pro/main.dart';
import 'package:aetherscan_pro/trigger_logic.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Fase 3 — BaselineEngine, Mediana/MAD, Z-Score & K2Controller', () {
    test('computeMedianAndMad ignora outlier singolo e restituisce mediana/MAD robusti', () {
      final stats = computeMedianAndMad([45.0, 45.2, 44.8, 45.1, 45.3, 1050.0]);
      expect(stats.median, closeTo(45.15, 0.1));
      expect(stats.mad, lessThan(1.0));
    });

    test('applyQuickTare rende isValid=true (isEstimatedStdDev=true) e sblocca Z-Score != 0', () {
      final be = BaselineEngine();
      final profile = be.applyQuickTare(48.0, defaultStdDev: 1.0);
      expect(profile.isEstimatedStdDev, isTrue);
      expect(profile.isValid, isTrue);

      final engine = DeterministicTriggerEngine(baseline: profile);
      final res = engine.evaluate(
        SensorReading(
          timestamp: DateTime.now(),
          emfMagnitude: 58.0,
          dynamicAcceleration: 0.0,
        ),
      );
      expect(res.deltaEmf, closeTo(10.0, 0.001));
      expect(res.zScoreEmf, closeTo(10.0, 0.001));
      expect(res.zScoreEmf, isNot(0.0));
    });

    test('K2Controller con smoothingAlpha=0.25 e deadband=0.6 assorbe rumore e scala su |ΔEMF|', () {
      final k2 = K2Controller(
        initialBaseline: 45.0,
        initiallyActive: true,
        smoothingAlpha: 0.25,
        deadbandUt: 0.6,
      );
      k2.tare(45.0);

      // Rumore ±0.5 µT sotto deadband -> delta 0, 1 LED
      k2.ingestRawEmf(45.5);
      expect(k2.deltaEmf, 0.0);
      expect(k2.activeLedCount, 1);

      // Campo forte +30 µT ripetuto -> sale fino a LED 5 (>= 20 µT netti)
      for (int i = 0; i < 15; i++) {
        k2.ingestRawEmf(75.0);
      }
      expect(k2.activeLedCount, 5);

      // Tara azzera delta
      k2.tare();
      expect(k2.deltaEmf, 0.0);
      expect(k2.activeLedCount, 1);
      k2.dispose();
    });
  });

  group('Fase 3 — UI Sensori Reali: N/D pressione, warm-up EMF, accuracy & offset', () {
    const audioChannel = MethodChannel('com.aetherscan.pro/audio');
    const sensorChannelName = 'com.aetherscan.pro/sensors';
    final codec = const StandardMethodCodec();
    StreamController<dynamic>? sensorCtrl;

    setUp(() {
      sensorCtrl = StreamController<dynamic>.broadcast();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(audioChannel, (MethodCall call) async {
        if (call.method == 'getDeviceHwid') return 'TEST-HWID';
        return true;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(sensorChannelName, (ByteData? message) async {
        final call = codec.decodeMethodCall(message);
        if (call.method == 'listen') {
          sensorCtrl!.stream.listen((event) {
            final encoded = codec.encodeSuccessEnvelope(event);
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .handlePlatformMessage(sensorChannelName, encoded, (_) {});
          });
          return codec.encodeSuccessEnvelope(null);
        }
        if (call.method == 'cancel') {
          return codec.encodeSuccessEnvelope(null);
        }
        return null;
      });
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(audioChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(sensorChannelName, null);
      await sensorCtrl?.close();
    });

    testWidgets('Pressione mostra N/D se assente, warm-up EMF sblocca Z != 0, accuracy e offset visibili',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const AetherScanProApp());
      await tester.pump(const Duration(milliseconds: 50));

      // Nessun valore finto 1013.3 o 42.0 all'avvio
      expect(find.text('1013.3'), findsNothing);
      expect(find.text('N/D'), findsNWidgets(2));
      expect(find.text('EMF MODULO (DC/ELF)'), findsOneWidget);

      // 1 campione uncalibrated -> avviso figura-8
      sensorCtrl!.add({'type': 'emf', 'value': 48.0, 'accuracy': 'uncalibrated'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('CALIBRA A 8'), findsOneWidget);

      // Completa warm-up di 20 campioni reali attorno a 48.0 µT (accuracy high)
      for (int i = 0; i < 20; i++) {
        sensorCtrl!.add({'type': 'emf', 'value': 48.0 + (i % 2) * 0.2, 'accuracy': 'high'});
      }
      await tester.pump();

      // Ora invia anomalia reale 58.0 µT -> Δ ~ +10 e Z != 0.0
      sensorCtrl!.add({'type': 'emf', 'value': 58.0, 'accuracy': 'high'});
      await tester.pump();
      expect(find.text('58.0'), findsOneWidget);
      expect(find.textContaining('Z=0.0'), findsNothing);

      // Campo > 200 µT -> avviso OFFSET/SORGENTE
      sensorCtrl!.add({'type': 'emf', 'value': 1050.0, 'accuracy': 'high'});
      await tester.pump();
      expect(find.textContaining('OFFSET/SORGENTE'), findsOneWidget);

      // Barometro reale aggiorna pressione da N/D a 1015.4
      sensorCtrl!.add({'type': 'pressure', 'value': 1015.4});
      await tester.pump();
      expect(find.text('1015.4'), findsOneWidget);
      expect(find.text('Barometro Reale'), findsOneWidget);

      await tester.pumpWidget(const Placeholder());
      await tester.pump();
    });
  });
}

