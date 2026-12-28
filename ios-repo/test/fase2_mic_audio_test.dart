import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aetherscan_pro/audio_suite.dart';
import 'package:aetherscan_pro/main.dart';

Uint8List _buildTestWavHeader({
  int audioFormat = 1,
  int numChannels = 1,
  int sampleRate = 48000,
  int bitsPerSample = 16,
  int dataSize = 96000,
}) {
  final byteRate = sampleRate * numChannels * bitsPerSample ~/ 8;
  final blockAlign = numChannels * bitsPerSample ~/ 8;
  final bytes = Uint8List(44);
  final bd = ByteData.sublistView(bytes);
  // RIFF
  bytes[0] = 0x52; bytes[1] = 0x49; bytes[2] = 0x46; bytes[3] = 0x46;
  bd.setUint32(4, 36 + dataSize, Endian.little);
  // WAVE
  bytes[8] = 0x57; bytes[9] = 0x41; bytes[10] = 0x56; bytes[11] = 0x45;
  // fmt 
  bytes[12] = 0x66; bytes[13] = 0x6D; bytes[14] = 0x74; bytes[15] = 0x20;
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, audioFormat, Endian.little);
  bd.setUint16(22, numChannels, Endian.little);
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, byteRate, Endian.little);
  bd.setUint16(32, blockAlign, Endian.little);
  bd.setUint16(34, bitsPerSample, Endian.little);
  // data
  bytes[36] = 0x64; bytes[37] = 0x61; bytes[38] = 0x74; bytes[39] = 0x61;
  bd.setUint32(40, dataSize, Endian.little);
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Fase 2 — DSP, RMS, FFT 2048 & Header WAV', () {
    test('computeRmsDbfs: silenzio -> -120.0 dBFS, sinusoide unitaria -> ~ -3.01 dBFS', () {
      expect(computeRmsDbfs([]), -120.0);
      expect(computeRmsDbfs(List<double>.filled(2048, 0.0)), -120.0);

      final sine = List<double>.generate(
        2048,
        (i) => sin(2.0 * pi * 1000.0 * i / 48000.0),
      );
      final db = computeRmsDbfs(sine);
      expect(db, closeTo(-3.01, 0.1));
    });

    test('FFTSpectrumEngine 2048 @ 48 kHz rileva tono puro 1000 Hz entro 1 bin', () {
      final fft = FFTSpectrumEngine(fftSize: 2048, sampleRate: 48000.0);
      final samples = List<double>.generate(
        2048,
        (i) => 0.5 * sin(2.0 * pi * 1000.0 * i / 48000.0),
      );
      final res = fft.analyze(samples);
      expect(res.magnitudesDbfs.length, 1024);
      expect(res.binResolutionHz, closeTo(23.4375, 0.01));
      expect((res.peakFrequencyHz - 1000.0).abs(), lessThanOrEqualTo(25.0));
      expect(res.peakMagnitudeDbfs, greaterThan(-20.0));
    });

    test('parseWavHeader valida PCM16 48 kHz mono e scarta header invalidi', () {
      final valid = _buildTestWavHeader();
      final info = parseWavHeader(valid);
      expect(info, isNotNull);
      expect(info!.isPcm16Mono48k, isTrue);
      expect(info.dataSize, 96000);

      expect(parseWavHeader(Uint8List(10)), isNull);
      final badFormat = _buildTestWavHeader(sampleRate: 22050);
      expect(parseWavHeader(badFormat)!.isPcm16Mono48k, isFalse);
    });
  });

  group('Fase 2 — Stati Mic, Permesso Negato, Android Stub, REC & Mutua Esclusione', () {
    const audioChannel = MethodChannel('com.aetherscan.pro/audio');
    final List<MethodCall> calls = [];
    dynamic nextStartMicResponse;
    dynamic nextStartRecResponse;
    dynamic nextStopRecResponse;

    setUp(() {
      calls.clear();
      nextStartMicResponse = {'ok': true, 'sampleRate': 48000, 'channels': 1, 'sessionMode': 'measurement'};
      nextStartRecResponse = {'ok': true, 'path': '/tmp/AetherScan_REC_20261228_190000.wav'};
      nextStopRecResponse = {'ok': true, 'path': '/tmp/AetherScan_REC_20261228_190000.wav', 'bytes': 96044, 'durationMs': 1000};

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(audioChannel, (MethodCall call) async {
        calls.add(call);
        if (call.method == 'getDeviceHwid') return 'TEST-HWID';
        if (call.method == 'startMic') return nextStartMicResponse;
        if (call.method == 'stopMic') return true;
        if (call.method == 'startRecording') return nextStartRecResponse;
        if (call.method == 'stopRecording') return nextStopRecResponse;
        return true;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(audioChannel, null);
    });

    testWidgets('Stato permesso negato e Android MIC_NOT_IMPLEMENTED_ANDROID', (WidgetTester tester) async {
      nextStartMicResponse = {'ok': false, 'error': 'PERMISSION_DENIED'};
      await tester.pumpWidget(const AetherScanProApp());
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('MIC 48kHz'));
      await tester.pump();
      expect(find.text('SPETTRO AUDIO (dBFS) • PERMESSO NEGATO'), findsOneWidget);
      expect(find.text('MIC PERMESSO NEGATO'), findsOneWidget);

      nextStartMicResponse = {'ok': false, 'error': 'MIC_NOT_IMPLEMENTED_ANDROID'};
      await tester.tap(find.text('MIC 48kHz'));
      await tester.pump();
      expect(find.text('SPETTRO AUDIO (dBFS) • SOLO iOS IN FASE 2'), findsOneWidget);
      expect(find.text('SOLO iOS IN FASE 2'), findsOneWidget);

      await tester.pumpWidget(const Placeholder());
      await tester.pump();
    });

    testWidgets('Attivazione MIC, REC WAV e mutua esclusione con Sweep', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(const AetherScanProApp());
      await tester.pump(const Duration(milliseconds: 50));

      // Avvia MIC reale (mocked iOS)
      await tester.tap(find.text('MIC 48kHz'));
      await tester.pump();
      expect(find.text('SPETTRO AUDIO (dBFS) • MIC ATTIVO 48kHz (.measurement)'), findsOneWidget);
      expect(find.text('STOP MIC'), findsOneWidget);

      // Avvia e ferma REC WAV
      await tester.tap(find.text('REC WAV'));
      await tester.pump();
      expect(find.text('SPETTRO AUDIO (dBFS) • REC WAV 48kHz (.measurement)'), findsOneWidget);
      expect(find.text('STOP REC'), findsOneWidget);

      await tester.tap(find.text('STOP REC'));
      await tester.pump();
      expect(find.text('REC WAV'), findsOneWidget);

      // Mutua esclusione: con MIC attivo, provando ad avviare lo Sweep non deve chiamare startStatic
      final scaffoldState = tester.firstState<ScaffoldState>(find.byType(Scaffold));
      scaffoldState.openDrawer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('AM/FM Spectral Sweep'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('AVVIA'));
      await tester.pump();
      expect(calls.where((c) => c.method == 'startStatic'), isEmpty);

      await tester.pumpWidget(const Placeholder());
      await tester.pump();
    });

    testWidgets('Mutua esclusione inversa: Sweep attivo blocca startMic', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(const AetherScanProApp());
      await tester.pump(const Duration(milliseconds: 50));

      // Vai in Spectral Sweep e avvia Sweep
      final scaffoldState = tester.firstState<ScaffoldState>(find.byType(Scaffold));
      scaffoldState.openDrawer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('AM/FM Spectral Sweep'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('AVVIA'));
      await tester.pump();
      expect(calls.where((c) => c.method == 'startStatic'), hasLength(1));

      // Torna in Metrology Pro e prova ad avviare MIC: deve rifiutare senza chiamare startMic
      scaffoldState.openDrawer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Metrology Pro'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('MIC 48kHz'));
      await tester.pump();
      expect(calls.where((c) => c.method == 'startMic'), isEmpty);

      await tester.pumpWidget(const Placeholder());
      await tester.pump();
    });
  });
}
