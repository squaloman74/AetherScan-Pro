import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aetherscan_pro/main.dart';
import 'package:aetherscan_pro/spectral_sweep_engine.dart';
import 'package:aetherscan_pro/spectral_sweep_view.dart';
import 'package:aetherscan_pro/vocal_trigger_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const audioChannel = MethodChannel('com.aetherscan.pro/audio');
  final List<MethodCall> audioCalls = [];

  setUp(() {
    audioCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, (MethodCall call) async {
      audioCalls.add(call);
      if (call.method == 'getDeviceHwid') return 'TEST-HWID';
      return true;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, null);
  });

  group('Fase 1 — Verità e Silenzio', () {
    testWidgets('Metrology Pro mostra EMF SNR separato e MIC NON ATTIVO senza picco 1420 Hz',
        (WidgetTester tester) async {
      await tester.pumpWidget(const AetherScanProApp());
      await tester.pump(const Duration(milliseconds: 150));

      // Etichette oneste presenti
      expect(find.text('EMF SNR'), findsOneWidget);
      expect(find.text('MIC NON ATTIVO'), findsOneWidget);
      expect(find.text('SPETTRO AUDIO (dBFS) • MIC NON ATTIVO'), findsOneWidget);
      expect(find.text('NESSUN SEGNALE'), findsOneWidget);

      // Vecchie etichette fuorvianti assenti
      expect(find.text('SNR / Audio Peak'), findsNothing);
      expect(find.textContaining('NOTCH 50Hz ATTIVO'), findsNothing);
      expect(find.textContaining('1420 Hz'), findsNothing);

      // Anche attivando Metrology Pro, nessun picco 1420 Hz e nessun speak TTS
      await tester.tap(find.text('ATTIVA'));
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.textContaining('1420 Hz'), findsNothing);
      expect(find.text('NESSUN SEGNALE'), findsOneWidget);
      expect(audioCalls.where((c) => c.method == 'speak'), isEmpty);

      await tester.pumpWidget(const Placeholder());
      await tester.pump();
    });

    testWidgets('Modulo vocale disattivato di default, non attiva TTS e mostra etichetta esplicita',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final engine = VocalTriggerEngine();
      expect(engine.isEnabled, isFalse);

      await tester.pumpWidget(const AetherScanProApp());
      await tester.pump(const Duration(milliseconds: 100));

      // Tocca l'icona vocale nella AppBar: deve restare disattivato in Fase 1
      await tester.tap(find.byIcon(Icons.voice_over_off));
      await tester.pump();
      expect(
        find.text('LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO'),
        findsOneWidget,
      );
      expect(audioCalls.where((c) => c.method == 'speak'), isEmpty);

      // Apri il Drawer e verifica etichetta onesta
      final scaffoldState = tester.firstState<ScaffoldState>(find.byType(Scaffold));
      scaffoldState.openDrawer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.text('LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO'),
        findsAtLeastNWidgets(1),
      );
      expect(find.textContaining('Zero dizionari o voci simulate'), findsNothing);

      await tester.pumpWidget(const Placeholder());
      await tester.pump();
    });

    testWidgets('SpectralSweepView dichiara sintesi Lorenz/sinusoide e assenza RF/mic',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SpectralSweepView(
              currentFrame: null,
              currentBand: SweepBand.fm,
              currentDirection: SweepDirection.paused,
              sweepIntervalMs: 100,
              currentEmf: 42.0,
              deltaEmf: 0.0,
              zScoreEmf: 0.0,
              currentDynamicAccel: 0.0,
              fftDbfs: List<double>.filled(64, -120.0),
              audioPeakHz: 0.0,
              currentVolume: 0.85,
              onBandChanged: (_) {},
              onIntervalChanged: (_) {},
              onDirectionChanged: (_) {},
              onVolumeChanged: (_) {},
              onTogglePause: () {},
            ),
          ),
        ),
      );

      expect(find.text('SPETTRO SINTESI LORENZ/SINUSOIDE (NO RF)'), findsOneWidget);
      expect(
        find.text('SINTESI LORENZ/SINUSOIDE MODULATA DAI SENSORI (NO RADIO RF REALE, NO MICROFONO).'),
        findsOneWidget,
      );
      expect(find.textContaining('ZERO DIZIONARI'), findsNothing);
    });
  });
}
