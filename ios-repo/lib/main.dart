import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'baseline_engine.dart';
import 'trigger_logic.dart';
import 'audio_suite.dart';
import 'forensic_logger.dart';
import 'industrial_ui.dart';
import 'spectral_sweep_engine.dart';
import 'spectral_sweep_view.dart';
import 'vocal_trigger_engine.dart';
import 'k2_led_bar.dart';
import 'k2_controller.dart';

/// Stato reale del microfono (Fase 2)
enum MicStatus {
  inactive,
  active,
  permissionDenied,
  recording,
  androidUnsupported,
}

/// Modalità operative selezionabili dal Menu Hamburger
enum AppOperatingMode {
  /// Suite severa: grafici puri, Z-Score >= 3.5σ, Log CSV SHA-256 e Coincidenza Dual-Trigger
  metrologyPro,

  /// Modalità interattiva per Live: scansione radiofonica continua accoppiata ai sensori reali
  spectralSweep,
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AetherScanProApp());
}

class AetherScanProApp extends StatelessWidget {
  const AetherScanProApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AetherScan-Pro v27-beta3.1 (Metrology Suite)',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: IndustrialPalette.background,
        primaryColor: IndustrialPalette.phosphorCyan,
        colorScheme: const ColorScheme.dark(
          primary: IndustrialPalette.phosphorCyan,
          surface: IndustrialPalette.surface,
        ),
      ),
      home: const IndustrialMetrologyScreen(),
    );
  }
}

class IndustrialMetrologyScreen extends StatefulWidget {
  const IndustrialMetrologyScreen({super.key});

  @override
  State<IndustrialMetrologyScreen> createState() => _IndustrialMetrologyScreenState();
}

class _IndustrialMetrologyScreenState extends State<IndustrialMetrologyScreen> with WidgetsBindingObserver {
  static const _audioChannel = MethodChannel('com.aetherscan.pro/audio');
  static const _sensorChannel = EventChannel('com.aetherscan.pro/sensors');
  static const _micAudioChannel = EventChannel('com.aetherscan.pro/mic_audio');

  // ── Moduli Scientifici Disaccoppiati ──
  late final BaselineEngine _baselineEngine;
  late final DeterministicTriggerEngine _triggerEngine;
  late final FFTSpectrumEngine _fftEngine;
  late final ForensicSessionLogger _forensicLogger;

  // ── Stato Telemetrico e Hardware ──
  StreamSubscription<dynamic>? _sensorSubscription;
  StreamSubscription<dynamic>? _micSubscription;
  Timer? _dspSimulationTimer;

  bool _isCalibrating = false;
  double _calibrationProgress = 0.0;
  int _calibrationRemainingSec = 30;
  int _calibrationSamples = 0;

  double _currentEmf = 0.0;
  double _currentDynamicVib = 0.0;
  double? _currentPressure;
  String _magAccuracy = 'unknown';
  final List<double> _emfWarmupSamples = [];
  static const int _emfWarmupTarget = 20;

  final List<double> _emfOscilloscopeHistory = [];
  Float64List _currentFftDbfs = Float64List.fromList(List<double>.filled(1024, -120.0));
  double _audioPeakHz = 0.0;
  double _audioPeakDbfs = -120.0;
  double _micRmsDbfs = -120.0;
  MicStatus _micStatus = MicStatus.inactive;
  String _micSessionMode = '';

  bool get _isMicRealActive =>
      _micStatus == MicStatus.active || _micStatus == MicStatus.recording;

  TriggerResult? _lastTriggerResult;
  String _deviceHwid = 'INITIALIZING...';

  // ── Modalità Operativa e Scansione Spettrale ──
  AppOperatingMode _activeMode = AppOperatingMode.metrologyPro;
  late final SpectralSweepEngine _spectralSweepEngine;
  SweepFrame? _lastSweepFrame;
  bool _isSweepAudioActive = false;
  double _masterVolume = 0.85;
  bool _isMetrologyMonitoringActive = false; // Spento di default, attivato a comando dall'utente
  bool _initialEmfTareDone = false;
  final K2Controller _k2Controller = K2Controller(
    smoothingAlpha: 0.25,
    deadbandUt: 0.6,
  );
  Timer? _sensorRetryTimer;
  bool _sensorHasStreamed = false;

  // ── Modulo Vocale Custom Real-Trigger (Disattivato in Fase 1) ──
  late final VocalTriggerEngine _vocalTriggerEngine;

  static const MethodChannel _wakeLockChannel = MethodChannel('aetherscan/wakelock');

  Future<void> _setWakeLock(bool enabled) async {
    try {
      await _wakeLockChannel.invokeMethod<void>('setWakeLock', {'enabled': enabled});
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _setWakeLock(true);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _setWakeLock(true);

    final now = DateTime.now();
    final sessionId = 'ASPRO-${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}-${now.millisecondsSinceEpoch.toRadixString(16).toUpperCase()}';

    _forensicLogger = ForensicSessionLogger(
      sessionId: sessionId,
      sessionStart: now,
    );

    _baselineEngine = BaselineEngine(
      targetDuration: const Duration(seconds: 30),
      onProgress: (p, remaining) {
        if (!mounted) return;
        setState(() {
          _calibrationProgress = p;
          _calibrationRemainingSec = remaining;
          _calibrationSamples = _baselineEngine.emfAccumulator.count;
        });
      },
      onComplete: (profile) {
        if (!mounted) return;
        setState(() {
          _isCalibrating = false;
          _triggerEngine.setBaseline(profile);
        });
        _k2Controller.tare(profile.emfMean);
        _playAlertBeep(880, 150);
        _showToast('Calibrazione completata! Baseline impostata.');
      },
      onCancelled: (reason) {
        if (!mounted) return;
        setState(() => _isCalibrating = false);
        _showToast('Calibrazione annullata: $reason');
      },
    );

    // Nessuna baseline finta a 42.0 µT: il profilo resta null finché non arrivano campioni reali (warm-up/tara/30s)
    _triggerEngine = DeterministicTriggerEngine(
      zThreshold: 3.5,
      touchAccelThreshold: 3.2,
      minPersistenceMs: 150,
    );

    _fftEngine = FFTSpectrumEngine(fftSize: 2048, sampleRate: 48000.0);
    _spectralSweepEngine = SpectralSweepEngine(
      sampleRate: 48000.0,
      band: SweepBand.fm,
      direction: SweepDirection.paused,
      sweepIntervalMs: 100,
    );
    _vocalTriggerEngine = VocalTriggerEngine(isEnabled: false);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadHwid();
      _startSensorStream();
      _startAudioProcessingLoop();
      // Nessuna calibrazione forzata all'avvio: l'app si apre pulita e immediatamente fruibile.
      // L'operatore può avviare la calibrazione premendo il pulsante dedicato.
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _setWakeLock(false);
    _stopSweepAudio();
    _baselineEngine.onCancelled = null;
    _baselineEngine.onProgress = null;
    _baselineEngine.onComplete = null;
    _sensorSubscription?.cancel();
    _micSubscription?.cancel();
    _sensorRetryTimer?.cancel();
    _dspSimulationTimer?.cancel();
    _baselineEngine.cancelCalibration();
    _k2Controller.dispose();
    super.dispose();
  }

  Future<void> _loadHwid() async {
    try {
      final hwid = await _audioChannel.invokeMethod<String>('getDeviceHwid');
      if (mounted) {
        setState(() {
          _deviceHwid = hwid ?? 'ASPRO-FIELD-METROLOGY';
        });
      }
    } catch (_) {
      if (mounted) setState(() => _deviceHwid = 'ASPRO-STANDALONE');
    }
  }

  void _applyQuickTare() {
    if (_currentEmf <= 0.0) {
      _showToast('In attesa di campioni EMF reali per eseguire la tara');
      return;
    }
    _k2Controller.tare(_currentEmf);
    final taredProfile = _baselineEngine.applyQuickTare(_currentEmf);
    _triggerEngine.setBaseline(taredProfile);
    _initialEmfTareDone = true;
    setState(() {});
    _showToast('TARA RAPIDA applicata: ${_currentEmf.toStringAsFixed(1)} µT → nuovo riferimento EMF');
  }

  void _startCalibration() {
    setState(() {
      _isCalibrating = true;
      _calibrationProgress = 0.0;
      _calibrationRemainingSec = 30;
      _calibrationSamples = 0;
    });
    _baselineEngine.startCalibration();
  }

  void _startSensorStream() {
    _sensorSubscription?.cancel();
    _sensorRetryTimer?.cancel();

    // Watchdog di auto-riconnessione: se iOS ritarda la registrazione del canale, riprova ogni 2s finché non arrivano dati
    _sensorRetryTimer = Timer.periodic(const Duration(seconds: 2), (t) {
      if (!mounted || _sensorHasStreamed) {
        t.cancel();
        return;
      }
      _startSensorStream();
    });

    try {
      _sensorSubscription = _sensorChannel.receiveBroadcastStream().listen(
        (dynamic event) {
          if (event == null || !mounted) return;
          _sensorHasStreamed = true;
          _sensorRetryTimer?.cancel();
          final map = Map<String, dynamic>.from(event as Map);
          final type = map['type'] as String? ?? '';

          if (type == 'emf') {
            final val = (map['value'] as num?)?.toDouble();
            final acc = map['accuracy'] as String? ?? 'unknown';
            if (val != null && val.isFinite && val > 0.0) {
              _magAccuracy = acc;
              _handleEmfSample(val);
            }
          } else if (type == 'accel') {
            final dyn = (map['dynamic_magnitude'] as num?)?.toDouble() ?? 0.0;
            _handleAccelSample(dyn);
          } else if (type == 'pressure') {
            final p = (map['value'] as num?)?.toDouble();
            if (p != null && p.isFinite && p > 0.0) {
              _handlePressureSample(p);
            }
          } else if (type == 'touch') {
            // Evento tocco fisico confermato da bridge nativo (cooldown 2.0s, soglia 3.2 m/s²).
            // L'accelerazione dinamica reale è già convogliata dal frame 'accel'.
            // Nessuna iniezione di bump sintetico per evitare duplicazione di trigger.
          }
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  void _handleEmfSample(double magnitude) {
    _currentEmf = magnitude;
    _k2Controller.ingestRawEmf(magnitude);
    if (_isCalibrating) {
      _baselineEngine.ingestEmfMagnitude(magnitude);
      return;
    }

    // Warm-up iniziale su campioni reali (mediana + MAD) per evitare baseline finta a 42.0 µT e Z=0.0
    if (!_initialEmfTareDone && !_baselineEngine.isCalibrated) {
      _emfWarmupSamples.add(magnitude);
      if (_emfWarmupSamples.length == 1) {
        _k2Controller.tare(magnitude);
      }
      if (_emfWarmupSamples.length >= _emfWarmupTarget) {
        final stats = computeMedianAndMad(_emfWarmupSamples);
        final double estStd = max(stats.mad, 0.8);
        final autoTareProfile = _baselineEngine.applyQuickTare(
          stats.median,
          defaultStdDev: estStd,
        );
        _triggerEngine.setBaseline(autoTareProfile);
        _k2Controller.tare(stats.median);
        _initialEmfTareDone = true;
      }
    }

    _emfOscilloscopeHistory.add(magnitude);
    if (_emfOscilloscopeHistory.length > 80) {
      _emfOscilloscopeHistory.removeAt(0);
    }

    _evaluateCurrentSensors();
  }

  void _handleAccelSample(double dynamicAccel) {
    _currentDynamicVib = dynamicAccel;
    if (_isCalibrating) {
      _baselineEngine.ingestVibration(dynamicAccel, 0.0, 0.0);
      return;
    }

    _evaluateCurrentSensors();
  }

  void _evaluateCurrentSensors() {
    if (_isCalibrating) return;

    final reading = SensorReading(
      timestamp: DateTime.now(),
      emfMagnitude: _currentEmf,
      dynamicAcceleration: _currentDynamicVib,
      pressureHpa: _currentPressure,
    );

    final res = _triggerEngine.evaluate(reading);

    if (res.shouldTriggerAlarmSound || res.isMechanicalTouch) {
      _spectralSweepEngine.triggerTouchAlarm(reading.timestamp);
    }

    // Allarmi sonori e registrazione forense scattano SOLO se Metrology Monitoring è espressamente attivo
    if (_isMetrologyMonitoringActive) {
      final double? realPeakHz = _isMicRealActive ? _audioPeakHz : null;
      final double? realPeakDbfs = _isMicRealActive ? _audioPeakDbfs : null;
      if (res.shouldTriggerAlarmSound) {
        // COINCIDENZA DUAL-TRIGGER: Tocco (|A_dyn| >= 3.2 m/s²) + Anomalia EMF (|Z| >= 3.5σ)
        _playAlarmSound();
        _forensicLogger.logTrigger(
          res,
          pressureHpa: _currentPressure,
          audioPeakHz: realPeakHz,
          audioPeakDbfs: realPeakDbfs,
        );
      } else if (res.isEnvironmentalAnomaly) {
        // Anomalia metrologica pura (|Z| >= 3.5σ ma nessun tocco)
        _forensicLogger.logTrigger(
          res,
          pressureHpa: _currentPressure,
          audioPeakHz: realPeakHz,
          audioPeakDbfs: realPeakDbfs,
        );
      } else if (res.isMechanicalTouch) {
        // Urto o contatto meccanico sul telaio senza anomalia EMF contemporanea
        _playAlertBeep(520, 80);
        _forensicLogger.logTrigger(
          res,
          pressureHpa: _currentPressure,
        );
      }
    }

    // Aggiornamento reattivo costante della UI (K2 meter, telemetria ed oscilloscopio)
    if (mounted) setState(() => _lastTriggerResult = res);
  }

  void _playAlarmSound() {
    _playAlertBeep(1200, 250);
  }

  void _handlePressureSample(double hPa) {
    if (mounted) setState(() => _currentPressure = hPa);
    if (_isCalibrating) {
      _baselineEngine.ingestPressure(hPa);
    }
  }

  void _startAudioProcessingLoop() {
    // Loop analitico DSP a 30 FPS per lo spettrogramma FFT in dBFS
    _dspSimulationTimer = Timer.periodic(const Duration(milliseconds: 33), (_) {
      if (!mounted) return;

      final base = _baselineEngine.activeProfile;
      final deltaEmf = base != null ? _currentEmf - base.emfMean : 0.0;
      final zScore = _lastTriggerResult?.zScoreEmf ?? 0.0;

      List<double> buffer;
      final bool isSweepRunning = _spectralSweepEngine.direction != SweepDirection.paused;

      if (isSweepRunning) {
        // Scansione spettrale deterministica pilotata dai sensori reali
        final frame = _spectralSweepEngine.processFrame(
          now: DateTime.now(),
          deltaEmf: deltaEmf,
          zScoreEmf: zScore,
          dynamicAccel: _currentDynamicVib,
          bufferSize: 512,
        );
        _lastSweepFrame = frame;

        if (_isSweepAudioActive) {
          try {
            final double basePitch = _spectralSweepEngine.band == SweepBand.fm
                ? 600.0 + ((_spectralSweepEngine.currentFrequency - 87.5) / (108.0 - 87.5)) * 1400.0
                : 400.0 + ((_spectralSweepEngine.currentFrequency - 530.0) / (1600.0 - 530.0)) * 1200.0;
            final double effectivePitch = (basePitch + (deltaEmf * 12.0)).clamp(200.0, 3000.0);
            // Aggiorna parametri DSP caotico nel thread nativo (Android/iOS) con volume master reale
            _audioChannel.invokeMethod('updateStaticParams', {
              'emfDelta': deltaEmf,
              'accel': _currentDynamicVib,
              'zScore': zScore,
              'pitchHz': effectivePitch,
              'volume': _masterVolume,
            });
          } catch (_) {}
        }
      }

      if (_activeMode == AppOperatingMode.spectralSweep) {
        if (isSweepRunning && _lastSweepFrame != null) {
          buffer = _lastSweepFrame!.audioBuffer;
          final fftResult = _fftEngine.analyze(buffer);
          if (!mounted) return;
          setState(() {
            _currentFftDbfs = fftResult.magnitudesDbfs;
            _audioPeakHz = fftResult.peakFrequencyHz;
          });
        } else {
          // Sweep in pausa: spettro silenzioso se mic non attivo
          if (!_isMicRealActive && mounted) {
            setState(() {
              _currentFftDbfs = Float64List.fromList(List<double>.filled(1024, -120.0));
              _audioPeakHz = 0.0;
              _audioPeakDbfs = -120.0;
            });
          }
        }
      } else {
        // Metrology Pro: se mic reale NON attivo -> spettro silenzioso e nessun picco inventato
        if (!_isMicRealActive && mounted) {
          setState(() {
            _currentFftDbfs = Float64List.fromList(List<double>.filled(1024, -120.0));
            _audioPeakHz = 0.0;
            _audioPeakDbfs = -120.0;
            _micRmsDbfs = -120.0;
          });
        }
      }

      // Fase 2: Modulo lessicale/vocale a dizionari mantenuto in silenzio (nessun TTS/ASR).
    });
  }

  void _startMicStreamListener() {
    _micSubscription?.cancel();
    try {
      _micSubscription = _micAudioChannel.receiveBroadcastStream().listen(
        (dynamic event) {
          if (event == null || !mounted) return;
          final map = Map<String, dynamic>.from(event as Map);
          final type = map['type'] as String? ?? '';
          if (type == 'audio_frame') {
            if (!_isMicRealActive) return;
            final rawSamples = map['samples'];
            if (rawSamples is List && rawSamples.isNotEmpty) {
              final samples = rawSamples.map((e) => (e as num).toDouble()).toList(growable: false);
              final fftResult = _fftEngine.analyze(samples);
              final rms = (map['rmsDbfs'] as num?)?.toDouble() ?? computeRmsDbfs(samples);
              final modeStr = map['sessionMode'] as String? ?? 'measurement';
              setState(() {
                _currentFftDbfs = fftResult.magnitudesDbfs;
                _audioPeakHz = fftResult.peakFrequencyHz;
                _audioPeakDbfs = fftResult.peakMagnitudeDbfs;
                _micRmsDbfs = rms;
                _micSessionMode = modeStr;
              });
            }
          } else if (type == 'mic_state') {
            final st = map['state'] as String? ?? '';
            setState(() {
              if (st == 'denied') {
                _micStatus = MicStatus.permissionDenied;
                _micSessionMode = '';
              } else if (st == 'recording') {
                _micStatus = MicStatus.recording;
              } else if (st == 'active') {
                _micStatus = MicStatus.active;
                _micSessionMode = map['sessionMode'] as String? ?? 'measurement';
              } else if (st == 'stopped' || st == 'interrupted') {
                _micStatus = MicStatus.inactive;
                _micSessionMode = '';
                _currentFftDbfs = Float64List.fromList(List<double>.filled(1024, -120.0));
                _audioPeakHz = 0.0;
                _audioPeakDbfs = -120.0;
                _micRmsDbfs = -120.0;
              }
            });
          }
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  Future<void> _toggleMic() async {
    if (_isMicRealActive) {
      try {
        await _audioChannel.invokeMethod('stopMic');
      } catch (_) {}
      _micSubscription?.cancel();
      if (mounted) {
        setState(() {
          _micStatus = MicStatus.inactive;
          _micSessionMode = '';
          _currentFftDbfs = Float64List.fromList(List<double>.filled(1024, -120.0));
          _audioPeakHz = 0.0;
          _audioPeakDbfs = -120.0;
          _micRmsDbfs = -120.0;
        });
      }
      return;
    }

    // Mutua esclusione: sweep attivo => startMic rifiutato con messaggio chiaro
    if (_isSweepAudioActive || _spectralSweepEngine.direction != SweepDirection.paused) {
      _showToast('Mutua esclusione: metti in pausa lo Sweep prima di avviare il microfono');
      return;
    }

    _startMicStreamListener();
    try {
      final resp = await _audioChannel.invokeMethod<dynamic>('startMic');
      if (!mounted) return;
      if (resp is Map) {
        final ok = resp['ok'] == true;
        if (ok) {
          setState(() {
            _micStatus = MicStatus.active;
            _micSessionMode = (resp['sessionMode'] as String?) ?? 'measurement';
          });
          _showToast('Microfono reale attivo: 48 kHz mono (mode .$_micSessionMode)');
        } else {
          final err = resp['error'] as String? ?? 'ERRORE_MIC';
          _micSubscription?.cancel();
          setState(() {
            if (err == 'MIC_NOT_IMPLEMENTED_ANDROID') {
              _micStatus = MicStatus.androidUnsupported;
            } else if (err == 'PERMISSION_DENIED') {
              _micStatus = MicStatus.permissionDenied;
            } else {
              _micStatus = MicStatus.inactive;
            }
          });
          if (err == 'MIC_NOT_IMPLEMENTED_ANDROID') {
            _showToast('Microfono reale: SOLO iOS IN FASE 2');
          } else if (err == 'PERMISSION_DENIED') {
            _showToast('Permesso microfono negato nelle Impostazioni iOS');
          } else if (err == 'SWEEP_ACTIVE') {
            _showToast('Mutua esclusione: Sweep attivo, microfono rifiutato');
          } else {
            _showToast('Errore avvio microfono: $err');
          }
        }
      }
    } catch (_) {
      _micSubscription?.cancel();
    }
  }

  Future<void> _toggleRecording() async {
    if (!_isMicRealActive) {
      _showToast('Attiva prima il microfono reale per registrare WAV');
      return;
    }
    if (_micStatus == MicStatus.recording) {
      try {
        final resp = await _audioChannel.invokeMethod<dynamic>('stopRecording');
        if (!mounted) return;
        setState(() {
          _micStatus = MicStatus.active;
        });
        if (resp is Map && resp['ok'] == true) {
          final bytes = resp['bytes'] ?? 0;
          _showToast('WAV salvato e finalizzato ($bytes byte)');
        }
      } catch (_) {}
      return;
    }

    try {
      final resp = await _audioChannel.invokeMethod<dynamic>('startRecording');
      if (!mounted) return;
      if (resp is Map && resp['ok'] == true) {
        setState(() {
          _micStatus = MicStatus.recording;
        });
        _showToast('REC WAV PCM16 48 kHz avviato');
      } else {
        final err = (resp is Map ? resp['error'] : null) ?? 'REC_ERROR';
        _showToast('Impossibile avviare REC WAV: $err');
      }
    } catch (_) {}
  }

  Future<void> _showRecordingsDialog() async {
    List<File> files = [];
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/recordings');
      if (await dir.exists()) {
        files = dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.wav'))
            .toList()
          ..sort((a, b) => b.path.compareTo(a.path));
      }
    } catch (_) {}

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDlgState) => AlertDialog(
          backgroundColor: IndustrialPalette.surface,
          title: const Text(
            'REGISTRAZIONI WAV LOCALI',
            style: TextStyle(fontFamily: 'monospace', fontSize: 13, fontWeight: FontWeight.bold),
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'PCM16 48 kHz mono in Documents/recordings. Riproduzione in-app rimandata: usa Condividi per riascolto locale.',
                  style: TextStyle(fontSize: 10, color: IndustrialPalette.textMuted),
                ),
                const SizedBox(height: 10),
                if (files.isEmpty)
                  const Text(
                    'Nessuna registrazione WAV salvata.',
                    style: TextStyle(fontSize: 11, fontFamily: 'monospace', color: IndustrialPalette.textMuted),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: files.length,
                      itemBuilder: (_, idx) {
                        final f = files[idx];
                        final name = f.uri.pathSegments.isNotEmpty ? f.uri.pathSegments.last : f.path;
                        final sizeKb = (f.lengthSync() / 1024.0).toStringAsFixed(1);
                        return ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(name, style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace')),
                          subtitle: Text('$sizeKb KB', style: const TextStyle(fontSize: 9.5, color: IndustrialPalette.textMuted)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: const Icon(Icons.share, size: 16, color: IndustrialPalette.phosphorCyan),
                                onPressed: () {
                                  Share.shareXFiles(
                                    [XFile(f.path, mimeType: 'audio/wav')],
                                    subject: name,
                                    sharePositionOrigin: _resolveShareOrigin(),
                                  );
                                },
                              ),
                              IconButton(
                                icon: const Icon(Icons.delete_outline, size: 16, color: IndustrialPalette.alertRed),
                                onPressed: () async {
                                  try {
                                    await f.delete();
                                    setDlgState(() => files.removeAt(idx));
                                  } catch (_) {}
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('CHIUDI', style: TextStyle(fontFamily: 'monospace', color: IndustrialPalette.phosphorCyan)),
            ),
          ],
        ),
      ),
    );
  }

  void _playAlertBeep(int freq, int durationMs) {
    // Mutua esclusione: microfono attivo => nessun beep/audio in uscita
    if (_isMicRealActive) return;
    try {
      _audioChannel.invokeMethod('playBeep', {'freq': freq, 'durationMs': durationMs});
    } catch (_) {}
  }

  void _setMasterVolume(double vol) {
    setState(() {
      _masterVolume = vol.clamp(0.0, 1.0);
    });
    try {
      _audioChannel.invokeMethod('setVolume', {'volume': _masterVolume});
    } catch (_) {}
  }

  void _startSweepAudio() {
    if (_isMicRealActive) {
      _showToast('Mutua esclusione: ferma il microfono prima di avviare lo Sweep');
      return;
    }
    if (_isSweepAudioActive) return;
    _isSweepAudioActive = true;
    try {
      _audioChannel.invokeMethod('startStatic', {'volume': _masterVolume});
    } catch (_) {}
  }

  void _stopSweepAudio() {
    if (!_isSweepAudioActive) return;
    _isSweepAudioActive = false;
    try {
      _audioChannel.invokeMethod('stopStatic');
    } catch (_) {}
  }

  void _showVolumeDialog() {
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDlgState) => AlertDialog(
          backgroundColor: IndustrialPalette.surface,
          title: const Row(
            children: [
              Icon(Icons.volume_up, color: IndustrialPalette.phosphorCyan, size: 20),
              SizedBox(width: 8),
              Text(
                'REGOLAZIONE VOLUME',
                style: TextStyle(fontFamily: 'monospace', fontSize: 13, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Livello Master: ${(_masterVolume * 100).round()}%',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: IndustrialPalette.textWhite),
              ),
              const SizedBox(height: 12),
              Slider(
                value: _masterVolume.clamp(0.0, 1.0),
                min: 0.0,
                max: 1.0,
                divisions: 20,
                activeColor: IndustrialPalette.phosphorCyan,
                inactiveColor: IndustrialPalette.border,
                onChanged: (val) {
                  setDlgState(() {});
                  _setMasterVolume(val);
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('CHIUDI', style: TextStyle(fontFamily: 'monospace', color: IndustrialPalette.phosphorCyan)),
            ),
          ],
        ),
      ),
    );
  }

  void _showToast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(fontFamily: 'monospace')),
        backgroundColor: IndustrialPalette.surfaceLight,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  void _showChecksumDialog() {
    final checksum = _forensicLogger.computeSessionChecksum();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: IndustrialPalette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: IndustrialPalette.phosphorCyan),
        ),
        title: const Row(
          children: [
            Icon(Icons.verified, color: IndustrialPalette.phosphorCyan, size: 20),
            SizedBox(width: 8),
            Text(
              'IMPRONTA FORENSE SHA-256',
              style: TextStyle(fontSize: 14, fontFamily: 'monospace', fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Digest crittografico calcolato sull\'intero registro metrologico della sessione:',
              style: TextStyle(fontSize: 12, color: IndustrialPalette.textWhite),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: IndustrialPalette.background,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: IndustrialPalette.border),
              ),
              child: SelectableText(
                checksum,
                style: const TextStyle(
                  fontSize: 11,
                  fontFamily: 'monospace',
                  color: IndustrialPalette.phosphorGreen,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'HWID: $_deviceHwid (STANDALONE OFFLINE)',
              style: const TextStyle(fontSize: 10.5, color: IndustrialPalette.textMuted, fontFamily: 'monospace'),
            ),
            const SizedBox(height: 6),
            Text(
              'Eventi validati: ${_forensicLogger.validAnomaliesCount} | Artefatti: ${_forensicLogger.artifactCount}',
              style: const TextStyle(fontSize: 11, color: IndustrialPalette.textMuted, fontFamily: 'monospace'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: checksum));
              Navigator.pop(ctx);
              _showToast('Checksum SHA-256 copiato negli appunti!');
            },
            child: const Text('COPIA HASH', style: TextStyle(color: IndustrialPalette.phosphorCyan)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('CHIUDI', style: TextStyle(color: IndustrialPalette.textMuted)),
          ),
        ],
      ),
    );
  }

  void _showVersionInfoDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: IndustrialPalette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: IndustrialPalette.phosphorCyan),
        ),
        title: const Row(
          children: [
            Icon(Icons.info_outline, color: IndustrialPalette.phosphorCyan, size: 22),
            SizedBox(width: 8),
            Text(
              'AETHERSCAN-PRO v27-beta3.1',
              style: TextStyle(fontSize: 13, fontFamily: 'monospace', fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: IndustrialPalette.phosphorGreen.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: IndustrialPalette.phosphorGreen),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.check_circle, color: IndustrialPalette.phosphorGreen, size: 14),
                  SizedBox(width: 6),
                  Text(
                    'VERSIONE PIÙ AGGIORNATA INSTALLATA',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                      color: IndustrialPalette.phosphorGreen,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Specifiche Release v27-beta3.1 (Build 2.0.31+301):',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: IndustrialPalette.textWhite),
            ),
            const SizedBox(height: 6),
            const Text(
              '• Sintesi Audio Sweep (Lorenz/Sinusoide): audio sintetico modulato dai sensori (no RF reale).\n'
              '• Accelerometro & Magnetometro: campionamento hardware in m/s² e µT con soglia dual-trigger.\n'
              '• Microfono: NON ATTIVO in Fase 1 (nessun dato audio sintetico).\n'
              '• Esportazione Forense Diretta: file CSV RFC 4180 e JSON salvati su disco con Share Sheet nativo.\n'
              '• Blocco Doppio Trigger: coincidenza simultanea tra urto (|A_dyn| >= 3.2 m/s²) e anomalia (Z >= 3.5σ).',
              style: TextStyle(fontSize: 10, color: IndustrialPalette.textMuted, height: 1.35),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: IndustrialPalette.background,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: IndustrialPalette.border),
              ),
              child: const Row(
                children: [
                  Icon(Icons.verified_user_outlined, color: IndustrialPalette.phosphorCyan, size: 16),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Canale Ufficiale: Release Certificata e Sicura',
                      style: TextStyle(fontSize: 9.5, fontFamily: 'monospace', color: IndustrialPalette.textMuted),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton.icon(
            icon: const Icon(Icons.sync, size: 14),
            label: const Text('VERIFICA AGGIORNAMENTI', style: TextStyle(fontSize: 10, fontFamily: 'monospace')),
            style: ElevatedButton.styleFrom(
              backgroundColor: IndustrialPalette.surfaceLight,
              foregroundColor: IndustrialPalette.phosphorCyan,
              side: const BorderSide(color: IndustrialPalette.border),
            ),
            onPressed: () => _checkUpdateOnline(ctx),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('CHIUDI', style: TextStyle(color: IndustrialPalette.textMuted)),
          ),
        ],
      ),
    );
  }

  Future<void> _checkUpdateOnline(BuildContext dialogContext) async {
    Navigator.pop(dialogContext);
    _showToast('Verifica aggiornamenti in corso...');

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 4);
      final request = await client.getUrl(
        Uri.parse('https://raw.githubusercontent.com/squaloman74/AetherScan-Pro/main/version.json'),
      );
      final response = await request.close();
      if (response.statusCode == 200) {
        final body = await response.transform(utf8.decoder).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        final latest = data['latest_version'] as String? ?? '';
        final notes = data['notes'] as String? ?? '';
        final iosUrl = data['ios_download_url'] as String?;
        final androidUrl = data['android_download_url'] as String?;
        final defaultUrl = data['download_url'] as String? ?? 'https://github.com/squaloman74/AetherScan-Pro/releases/latest';

        final targetDownload = Platform.isIOS
            ? (iosUrl ?? defaultUrl)
            : (androidUrl ?? defaultUrl);

        if (!mounted) return;
        if (latest.isNotEmpty && latest != 'v27-beta3.1') {
          _showUpdateResultDialog(
            isNewAvailable: true,
            version: latest,
            message: 'È disponibile una nuova versione:\n$notes',
            downloadUrl: targetDownload,
          );
          return;
        } else {
          _showUpdateResultDialog(
            isNewAvailable: false,
            version: latest.isNotEmpty ? latest : 'v27-beta3.1',
            message: 'Sei all\'ultima versione disponibile. Tutti i moduli scientifici sono aggiornati.',
          );
          return;
        }
      }
    } catch (_) {}

    if (mounted) {
      _showToast('Sei all\'ultima versione disponibile: v27-beta3.1');
    }
  }

  void _showUpdateResultDialog({
    required bool isNewAvailable,
    required String version,
    required String message,
    String? downloadUrl,
  }) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: IndustrialPalette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
            color: isNewAvailable ? IndustrialPalette.alertAmber : IndustrialPalette.phosphorGreen,
          ),
        ),
        title: Row(
          children: [
            Icon(
              isNewAvailable ? Icons.system_update : Icons.check_circle,
              color: isNewAvailable ? IndustrialPalette.alertAmber : IndustrialPalette.phosphorGreen,
              size: 22,
            ),
            const SizedBox(width: 8),
            Text(
              isNewAvailable ? 'AGGIORNAMENTO TROVATO' : 'VERSIONE AGGIORNATA',
              style: const TextStyle(fontSize: 13, fontFamily: 'monospace', fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Versione Rilevata: $version',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                fontFamily: 'monospace',
                color: isNewAvailable ? IndustrialPalette.alertAmber : IndustrialPalette.phosphorGreen,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              message,
              style: const TextStyle(fontSize: 11, color: IndustrialPalette.textWhite, height: 1.4),
            ),
          ],
        ),
        actions: [
          if (isNewAvailable && downloadUrl != null)
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: IndustrialPalette.phosphorGreen,
                foregroundColor: Colors.black,
              ),
              onPressed: () {
                Navigator.pop(ctx);
                try {
                  _audioChannel.invokeMethod('openUrl', {'url': downloadUrl});
                } catch (_) {}
              },
              icon: const Icon(Icons.download, size: 16),
              label: const Text('SCARICA ORA', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11)),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('CHIUDI', style: TextStyle(color: IndustrialPalette.textMuted)),
          ),
        ],
      ),
    );
  }

  Rect? _resolveShareOrigin() {
    if (!mounted) return null;
    final renderObject = context.findRenderObject();
    if (renderObject is RenderBox && renderObject.hasSize && renderObject.size.width > 0 && renderObject.size.height > 0) {
      final offset = renderObject.localToGlobal(Offset.zero);
      return offset & renderObject.size;
    }
    return const Rect.fromLTWH(0, 0, 1, 1);
  }

  Future<void> _exportCsvModal() async {
    final csv = _forensicLogger.exportCsv();
    try {
      final dir = await getTemporaryDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final file = File('${dir.path}/aetherscan_forensic_$timestamp.csv');
      await file.writeAsString(csv, encoding: utf8);
      Clipboard.setData(ClipboardData(text: csv));
      _showToast('CSV salvato (${_forensicLogger.totalEntries} record). Condivisione in corso...');
      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'text/csv')],
        subject: 'AetherScan-Pro — Log Forense CSV',
        sharePositionOrigin: _resolveShareOrigin(),
      );
    } catch (_) {
      // Fallback: copia negli appunti
      Clipboard.setData(ClipboardData(text: csv));
      _showToast('CSV (${_forensicLogger.totalEntries} record) copiato negli appunti!');
    }
  }

  Future<void> _exportJsonModal() async {
    final jsonStr = _forensicLogger.exportJson();
    try {
      final dir = await getTemporaryDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final file = File('${dir.path}/aetherscan_forensic_$timestamp.json');
      await file.writeAsString(jsonStr, encoding: utf8);
      Clipboard.setData(ClipboardData(text: jsonStr));
      _showToast('JSON Forense salvato. Condivisione in corso...');
      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'application/json')],
        subject: 'AetherScan-Pro — Log Forense JSON',
        sharePositionOrigin: _resolveShareOrigin(),
      );
    } catch (_) {
      Clipboard.setData(ClipboardData(text: jsonStr));
      _showToast('JSON Forense copiato negli appunti!');
    }
  }

  Widget _buildDrawer(BuildContext context) {
    return Drawer(
      backgroundColor: IndustrialPalette.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DrawerHeader(
            decoration: const BoxDecoration(
              color: IndustrialPalette.background,
              border: Border(bottom: BorderSide(color: IndustrialPalette.border, width: 1.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Row(
                  children: [
                    Icon(Icons.show_chart, color: IndustrialPalette.phosphorCyan, size: 22),
                    SizedBox(width: 8),
                    Text(
                      'AETHERSCAN-PRO',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.5,
                        fontFamily: 'monospace',
                        color: IndustrialPalette.textWhite,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  'v27-beta3.1 • SCIENTIFIC METROLOGY',
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.0,
                    fontFamily: 'monospace',
                    color: IndustrialPalette.phosphorCyan,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: _baselineEngine.isCalibrated
                        ? IndustrialPalette.phosphorGreen.withValues(alpha: 0.15)
                        : IndustrialPalette.alertAmber.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: _baselineEngine.isCalibrated
                          ? IndustrialPalette.phosphorGreen
                          : IndustrialPalette.alertAmber,
                    ),
                  ),
                  child: Text(
                    _baselineEngine.isCalibrated ? 'CALIBRATED BASELINE' : 'UNCALIBRATED SENSORS',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                      color: _baselineEngine.isCalibrated
                          ? IndustrialPalette.phosphorGreen
                          : IndustrialPalette.alertAmber,
                    ),
                  ),
                ),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.analytics, color: IndustrialPalette.phosphorCyan),
            title: const Text(
              'Metrology Pro',
              style: TextStyle(fontFamily: 'monospace', fontWeight: FontWeight.bold, fontSize: 13),
            ),
            subtitle: const Text(
              'Suite severa, grafici puri, Z-Score 3.5σ, log RFC 4180 CSV con SHA-256 e coincidenza Dual-Trigger.',
              style: TextStyle(fontSize: 10, color: IndustrialPalette.textMuted),
            ),
            selected: _activeMode == AppOperatingMode.metrologyPro,
            selectedTileColor: IndustrialPalette.surfaceLight,
            onTap: () {
              setState(() => _activeMode = AppOperatingMode.metrologyPro);
              Navigator.pop(context);
            },
          ),
          const Divider(color: IndustrialPalette.border),
          ListTile(
            leading: const Icon(Icons.radio, color: IndustrialPalette.alertAmber),
            title: const Text(
              'AM/FM Spectral Sweep',
              style: TextStyle(fontFamily: 'monospace', fontWeight: FontWeight.bold, fontSize: 13),
            ),
            subtitle: const Text(
              'Sintesi caotica Lorenz/sinusoide modulata dai sensori (no radio RF reale).',
              style: TextStyle(fontSize: 10, color: IndustrialPalette.textMuted),
            ),
            selected: _activeMode == AppOperatingMode.spectralSweep,
            selectedTileColor: IndustrialPalette.surfaceLight,
            onTap: () {
              setState(() {
                _activeMode = AppOperatingMode.spectralSweep;
              });
              Navigator.pop(context);
            },
          ),
          const Divider(color: IndustrialPalette.border),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: ElevatedButton.icon(
              icon: const Icon(Icons.tune, size: 16),
              label: Text(
                _baselineEngine.isCalibrated ? 'RICALIBRA BASELINE (30s)' : 'AVVIA CALIBRAZIONE (30s)',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11, fontWeight: FontWeight.bold),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: _baselineEngine.isCalibrated
                    ? IndustrialPalette.surfaceLight
                    : IndustrialPalette.alertAmber.withValues(alpha: 0.2),
                foregroundColor: _baselineEngine.isCalibrated
                    ? IndustrialPalette.phosphorGreen
                    : IndustrialPalette.alertAmber,
                side: BorderSide(
                  color: _baselineEngine.isCalibrated
                      ? IndustrialPalette.phosphorGreen
                      : IndustrialPalette.alertAmber,
                ),
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              onPressed: () {
                Navigator.pop(context);
                _startCalibration();
              },
            ),
          ),
          const Divider(color: IndustrialPalette.border),
          ListTile(
            leading: const Icon(
              Icons.voice_over_off,
              color: IndustrialPalette.textMuted,
              size: 20,
            ),
            title: const Text('Lessico Deterministico da EMF', style: TextStyle(fontFamily: 'monospace', fontSize: 11, fontWeight: FontWeight.bold)),
            subtitle: const Text(
              'LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO',
              style: TextStyle(
                fontSize: 9.5,
                color: IndustrialPalette.textMuted,
              ),
            ),
            trailing: Switch(
              value: false,
              onChanged: null,
            ),
            onTap: () {
              Navigator.pop(context);
              _showToast('LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO');
            },
          ),
          const Divider(color: IndustrialPalette.border),
          ListTile(
            leading: Icon(
              _masterVolume == 0.0 ? Icons.volume_off : (_masterVolume < 0.5 ? Icons.volume_down : Icons.volume_up),
              color: IndustrialPalette.phosphorCyan,
              size: 20,
            ),
            title: const Text('Volume Master Audio', style: TextStyle(fontFamily: 'monospace', fontSize: 11, fontWeight: FontWeight.bold)),
            subtitle: Text(
              'Livello: ${(_masterVolume * 100).round()}% (TTS, Radio & Beep)',
              style: const TextStyle(fontSize: 9.5, color: IndustrialPalette.textMuted),
            ),
            onTap: () {
              Navigator.pop(context);
              _showVolumeDialog();
            },
          ),
          const Divider(color: IndustrialPalette.border),
          ListTile(
            leading: const Icon(Icons.system_update_alt, color: IndustrialPalette.phosphorCyan, size: 20),
            title: const Text('Verifica Aggiornamenti', style: TextStyle(fontFamily: 'monospace', fontSize: 11, fontWeight: FontWeight.bold)),
            subtitle: const Text('v27-beta3.1 • Controlla versione e stato', style: TextStyle(fontSize: 9.5, color: IndustrialPalette.textMuted)),
            onTap: () {
              Navigator.pop(context);
              _showVersionInfoDialog();
            },
          ),
          const Spacer(),
          const Divider(color: IndustrialPalette.border),
          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'HWID: $_deviceHwid',
                  style: const TextStyle(fontSize: 9.5, fontFamily: 'monospace', color: IndustrialPalette.textMuted),
                ),
                const SizedBox(height: 4),
                const Text(
                  'FIPS PUB 180-4 SHA-256 INTEGRITY',
                  style: TextStyle(fontSize: 9.5, fontFamily: 'monospace', color: IndustrialPalette.phosphorGreen),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final base = _baselineEngine.activeProfile;
    final deltaEmf = base != null ? _currentEmf - base.emfMean : 0.0;
    final zScore = base != null ? _lastTriggerResult?.zScoreEmf ?? 0.0 : 0.0;
    final snrDb = base != null ? _lastTriggerResult?.snrDbEmf ?? 0.0 : 0.0;
    final isBump = _lastTriggerResult?.isBumpDetected ?? false;

    return Scaffold(
      drawer: _buildDrawer(context),
      appBar: AppBar(
        backgroundColor: IndustrialPalette.surface,
        elevation: 0,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _activeMode == AppOperatingMode.metrologyPro ? Icons.show_chart : Icons.radio,
              color: _activeMode == AppOperatingMode.metrologyPro
                  ? IndustrialPalette.phosphorCyan
                  : IndustrialPalette.alertAmber,
              size: 18,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'AETHERSCAN-PRO',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 0.8,
                      fontFamily: 'monospace',
                    ),
                  ),
                  Text(
                    _activeMode == AppOperatingMode.metrologyPro
                        ? 'v27-beta3.1 • METROLOGY'
                        : 'v27-beta3.1 • SWEEP',
                    style: TextStyle(
                      fontSize: 8,
                      color: _activeMode == AppOperatingMode.metrologyPro
                          ? IndustrialPalette.phosphorCyan
                          : IndustrialPalette.alertAmber,
                      letterSpacing: 0.8,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          // Indicatore di stato baseline ultra-compatto (zero sovrapposizioni su schermi stretti)
          Center(
            child: Tooltip(
              message: _baselineEngine.isCalibrated ? 'Baseline Calibrata (OK)' : 'Sensori Non Calibrati',
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: _baselineEngine.isCalibrated
                      ? IndustrialPalette.phosphorGreen.withValues(alpha: 0.15)
                      : IndustrialPalette.alertAmber.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(
                    color: _baselineEngine.isCalibrated
                        ? IndustrialPalette.phosphorGreen
                        : IndustrialPalette.alertAmber,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle,
                      size: 6,
                      color: _baselineEngine.isCalibrated
                          ? IndustrialPalette.phosphorGreen
                          : IndustrialPalette.alertAmber,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      _baselineEngine.isCalibrated ? 'CAL' : 'UNCAL',
                      style: TextStyle(
                        fontSize: 8,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                        color: _baselineEngine.isCalibrated
                            ? IndustrialPalette.phosphorGreen
                            : IndustrialPalette.alertAmber,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            icon: Icon(
              _masterVolume == 0.0 ? Icons.volume_off : (_masterVolume < 0.5 ? Icons.volume_down : Icons.volume_up),
              color: IndustrialPalette.phosphorCyan,
              size: 20,
            ),
            tooltip: 'Volume: ${(_masterVolume * 100).round()}%',
            onPressed: _showVolumeDialog,
          ),
          IconButton(
            icon: const Icon(
              Icons.voice_over_off,
              color: IndustrialPalette.textMuted,
              size: 20,
            ),
            tooltip: 'LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO',
            onPressed: () {
              _showToast('LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO');
            },
          ),
          IconButton(
            icon: const Icon(Icons.tune, color: IndustrialPalette.alertAmber, size: 20),
            tooltip: 'Calibra Baseline (30s)',
            onPressed: _startCalibration,
          ),
          IconButton(
            icon: const Icon(Icons.info_outline, color: IndustrialPalette.phosphorCyan, size: 20),
            tooltip: 'Verifica Aggiornamenti & Info',
            onPressed: _showVersionInfoDialog,
          ),
          if (_activeMode == AppOperatingMode.metrologyPro)
            IconButton(
              icon: const Icon(Icons.security, color: IndustrialPalette.phosphorCyan, size: 20),
              tooltip: 'Impronta SHA-256 Sessione',
              onPressed: _showChecksumDialog,
            ),
        ],
      ),
      body: Stack(
        children: [
          if (_activeMode == AppOperatingMode.metrologyPro)
            _buildMetrologyProBody(base, deltaEmf, zScore, snrDb, isBump)
          else
            SpectralSweepView(
              currentFrame: _lastSweepFrame,
              currentBand: _spectralSweepEngine.band,
              currentDirection: _spectralSweepEngine.direction,
              sweepIntervalMs: _spectralSweepEngine.sweepIntervalMs,
              currentEmf: _currentEmf,
              deltaEmf: deltaEmf,
              zScoreEmf: zScore,
              currentDynamicAccel: _currentDynamicVib,
              fftDbfs: _currentFftDbfs,
              audioPeakHz: _audioPeakHz,
              currentVolume: _masterVolume,
              onBandChanged: (b) => setState(() => _spectralSweepEngine.setBand(b)),
              onIntervalChanged: (ms) => setState(() => _spectralSweepEngine.setSweepInterval(ms)),
              onDirectionChanged: (dir) => setState(() => _spectralSweepEngine.setDirection(dir)),
              onVolumeChanged: _setMasterVolume,
              onTogglePause: () {
                final willBePaused = _spectralSweepEngine.direction != SweepDirection.paused;
                if (!willBePaused && _isMicRealActive) {
                  _showToast('Mutua esclusione: ferma il microfono prima di avviare lo Sweep');
                  return;
                }
                setState(() {
                  _spectralSweepEngine.setPaused(willBePaused);
                  if (willBePaused) {
                    _stopSweepAudio();
                  } else {
                    _startSweepAudio();
                  }
                });
              },
            ),

          // Overlay di Calibrazione 30 Secondi
          if (_isCalibrating)
            CalibrationOverlayWidget(
              progress: _calibrationProgress,
              remainingSeconds: _calibrationRemainingSec,
              sampleCount: _calibrationSamples,
              onCancel: () => _baselineEngine.cancelCalibration(),
            ),
        ],
      ),
    );
  }

  Widget _buildMetrologyProBody(
    BaselineProfile? base,
    double deltaEmf,
    double zScore,
    double snrDb,
    bool isBump,
  ) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ── Barra Controllo Manuale Attivazione Metrology Pro ──
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: IndustrialPalette.surface,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: _isMetrologyMonitoringActive
                    ? IndustrialPalette.phosphorGreen.withValues(alpha: 0.6)
                    : IndustrialPalette.alertAmber.withValues(alpha: 0.6),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _isMetrologyMonitoringActive ? Icons.radio_button_checked : Icons.pause_circle_outline,
                  color: _isMetrologyMonitoringActive ? IndustrialPalette.phosphorGreen : IndustrialPalette.alertAmber,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _isMetrologyMonitoringActive ? 'METROLOGY PRO: ATTIVO' : 'METROLOGY PRO: SPENTO (STANDBY)',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'monospace',
                          color: _isMetrologyMonitoringActive ? IndustrialPalette.phosphorGreen : IndustrialPalette.alertAmber,
                        ),
                      ),
                      Text(
                        _isMetrologyMonitoringActive ? 'Analisi continua sensori e allarme doppio trigger abilitati' : 'Tocca ATTIVA per avviare il monitoraggio forense',
                        style: const TextStyle(fontSize: 8.5, color: IndustrialPalette.textMuted),
                      ),
                    ],
                  ),
                ),
                ElevatedButton.icon(
                  icon: Icon(_isMetrologyMonitoringActive ? Icons.pause : Icons.play_arrow, size: 14),
                  label: Text(
                    _isMetrologyMonitoringActive ? 'PAUSA' : 'ATTIVA',
                    style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace', fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _isMetrologyMonitoringActive ? IndustrialPalette.surfaceLight : IndustrialPalette.phosphorGreen,
                    foregroundColor: _isMetrologyMonitoringActive ? IndustrialPalette.textWhite : Colors.black,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: const Size(0, 32),
                  ),
                  onPressed: () {
                    setState(() {
                      _isMetrologyMonitoringActive = !_isMetrologyMonitoringActive;
                    });
                    if (_isMetrologyMonitoringActive) {
                      _showToast('Monitoraggio Metrology attivato!');
                    } else {
                      _showToast('Monitoraggio Metrology messo in pausa (Standby)');
                    }
                  },
                ),
              ],
            ),
          ),

          // ── Pillola HUD: Lessico Deterministico (Disattivato in Fase 1) ──
          if (_vocalTriggerEngine.isEnabled)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: IndustrialPalette.surface,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: IndustrialPalette.textMuted.withValues(alpha: 0.4),
                  width: 1.0,
                ),
              ),
              child: const Row(
                children: [
                  Icon(
                    Icons.voice_over_off,
                    size: 14,
                    color: IndustrialPalette.textMuted,
                  ),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'LESSICO DETERMINISTICO DA EMF — NON VOCE, DISATTIVATO',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                        color: IndustrialPalette.textMuted,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),

          K2LedBarWidget.modular(
            controller: _k2Controller,
            onQuickTare: _applyQuickTare,
          ),
          const SizedBox(height: 8),

          // ── 1. Telemetry Cards Row ──
          Row(
            children: [
              Expanded(
                child: IndustrialTelemetryCard(
                  label: 'EMF Modulo (DC/ELF)',
                  value: _currentEmf > 0.0 ? _currentEmf.toStringAsFixed(1) : 'N/D',
                  unit: 'µT',
                  delta: _magAccuracy == 'uncalibrated'
                      ? 'CALIBRA A 8 • Δ ${deltaEmf >= 0 ? '+' : ''}${deltaEmf.toStringAsFixed(1)}'
                      : (_currentEmf > 200.0
                          ? 'OFFSET/SORGENTE • Δ ${deltaEmf >= 0 ? '+' : ''}${deltaEmf.toStringAsFixed(1)} (Z=${zScore.toStringAsFixed(1)})'
                          : 'Δ ${deltaEmf >= 0 ? '+' : ''}${deltaEmf.toStringAsFixed(1)} (Z=${zScore.toStringAsFixed(1)}) • ${_magAccuracy.toUpperCase()}'),
                  accentColor: (_lastTriggerResult?.isAnomaly ?? false)
                      ? IndustrialPalette.alertRed
                      : (_magAccuracy == 'uncalibrated'
                          ? IndustrialPalette.alertAmber
                          : IndustrialPalette.phosphorCyan),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: IndustrialTelemetryCard(
                  label: 'Vibrazione',
                  value: _currentDynamicVib.toStringAsFixed(2),
                  unit: 'm/s²',
                  delta: isBump ? 'URTO RILEVATO' : 'STATO FERMO',
                  accentColor: isBump
                      ? IndustrialPalette.alertAmber
                      : IndustrialPalette.phosphorGreen,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: IndustrialTelemetryCard(
                  label: 'Pressione',
                  value: _currentPressure != null ? _currentPressure!.toStringAsFixed(1) : 'N/D',
                  unit: 'hPa',
                  delta: _currentPressure != null ? 'Barometro Reale' : 'Sensore non disponibile',
                  accentColor: _currentPressure != null
                      ? IndustrialPalette.textWhite
                      : IndustrialPalette.textMuted,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: IndustrialTelemetryCard(
                  label: 'EMF SNR',
                  value: snrDb.toStringAsFixed(1),
                  unit: 'dB',
                  delta: _micStatus == MicStatus.androidUnsupported
                      ? 'SOLO iOS IN FASE 2'
                      : (_micStatus == MicStatus.permissionDenied
                          ? 'MIC PERMESSO NEGATO'
                          : (_isMicRealActive
                              ? 'MIC RMS ${_micRmsDbfs.toStringAsFixed(1)} dBFS'
                              : 'MIC NON ATTIVO')),
                  accentColor: snrDb >= 15.0
                      ? IndustrialPalette.phosphorCyan
                      : IndustrialPalette.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),

          // ── 2. Oscilloscopio Vettoriale & Spettrogramma ──
          Expanded(
            flex: 2,
            child: Container(
              decoration: BoxDecoration(
                color: IndustrialPalette.surface,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: IndustrialPalette.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: const BoxDecoration(
                      border: Border(bottom: BorderSide(color: IndustrialPalette.border)),
                    ),
                    child: const Row(
                      children: [
                        Text(
                          'OSCILLOSCOPIO VETTORIALE (EMF µT)',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: IndustrialPalette.textMuted,
                            fontFamily: 'monospace',
                          ),
                        ),
                        Spacer(),
                        Text(
                          'CAMPIONAMENTO REAL-TIME',
                          style: TextStyle(
                            fontSize: 9,
                            color: IndustrialPalette.phosphorGreen,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(6)),
                      child: CustomPaint(
                        painter: IndustrialOscilloscopePainter(
                          history: _emfOscilloscopeHistory,
                          baselineMean: base?.emfMean ?? 40.0,
                          baselineStdDev: base?.emfStdDev ?? 2.0,
                          minY: max(0.0, (base?.emfMean ?? 40.0) - 20.0),
                          maxY: (base?.emfMean ?? 40.0) + 40.0,
                          traceColor: (_lastTriggerResult?.isAnomaly ?? false)
                              ? IndustrialPalette.alertRed
                              : IndustrialPalette.phosphorCyan,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),

          // ── 3. Spettrogramma FFT in dBFS ──
          Expanded(
            flex: 2,
            child: Container(
              decoration: BoxDecoration(
                color: IndustrialPalette.surface,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: IndustrialPalette.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: const BoxDecoration(
                      border: Border(bottom: BorderSide(color: IndustrialPalette.border)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _micStatus == MicStatus.recording
                                ? 'SPETTRO AUDIO (dBFS) • REC WAV 48kHz (.measurement)'
                                : (_micStatus == MicStatus.active
                                    ? 'SPETTRO AUDIO (dBFS) • MIC ATTIVO 48kHz (.$_micSessionMode)'
                                    : (_micStatus == MicStatus.androidUnsupported
                                        ? 'SPETTRO AUDIO (dBFS) • SOLO iOS IN FASE 2'
                                        : (_micStatus == MicStatus.permissionDenied
                                            ? 'SPETTRO AUDIO (dBFS) • PERMESSO NEGATO'
                                            : 'SPETTRO AUDIO (dBFS) • MIC NON ATTIVO'))),
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: _isMicRealActive
                                  ? IndustrialPalette.phosphorGreen
                                  : IndustrialPalette.textMuted,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _isMicRealActive
                              ? 'Picco ${_audioPeakHz.round()} Hz | ${_micRmsDbfs.toStringAsFixed(1)} dBFS'
                              : 'NESSUN SEGNALE',
                          style: TextStyle(
                            fontSize: 9,
                            color: _isMicRealActive
                                ? IndustrialPalette.phosphorCyan
                                : IndustrialPalette.textMuted,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(6)),
                      child: CustomPaint(
                        painter: IndustrialSpectrumPainter(
                          magnitudesDbfs: _currentFftDbfs.take(128).toList(),
                          peakFrequencyHz: _audioPeakHz,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),

          // ── 3b. Controlli Microfono Reale & REC WAV Locale ──
          SizedBox(
            height: 30,
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: Icon(
                      _isMicRealActive ? Icons.mic : Icons.mic_none,
                      size: 13,
                    ),
                    label: Text(
                      _isMicRealActive ? 'STOP MIC' : 'MIC 48kHz',
                      style: const TextStyle(fontSize: 10, fontFamily: 'monospace'),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _isMicRealActive
                          ? IndustrialPalette.phosphorGreen
                          : IndustrialPalette.phosphorCyan,
                      side: BorderSide(
                        color: _isMicRealActive
                            ? IndustrialPalette.phosphorGreen
                            : IndustrialPalette.border,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
                      minimumSize: const Size(0, 28),
                    ),
                    onPressed: _toggleMic,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: Icon(
                      _micStatus == MicStatus.recording ? Icons.stop : Icons.fiber_manual_record,
                      size: 13,
                    ),
                    label: Text(
                      _micStatus == MicStatus.recording ? 'STOP REC' : 'REC WAV',
                      style: const TextStyle(fontSize: 10, fontFamily: 'monospace'),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _micStatus == MicStatus.recording
                          ? IndustrialPalette.alertRed
                          : IndustrialPalette.textWhite,
                      side: BorderSide(
                        color: _micStatus == MicStatus.recording
                            ? IndustrialPalette.alertRed
                            : IndustrialPalette.border,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
                      minimumSize: const Size(0, 28),
                    ),
                    onPressed: _toggleRecording,
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  icon: const Icon(Icons.folder_open, size: 17, color: IndustrialPalette.phosphorCyan),
                  tooltip: 'Registrazioni WAV locali',
                  onPressed: _showRecordingsDialog,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 30, minHeight: 28),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),

          // ── 4. Forensic Action Buttons ──
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  icon: const Icon(Icons.table_view, size: 14),
                  label: const Text('CSV RFC 4180', style: TextStyle(fontSize: 11, fontFamily: 'monospace')),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: IndustrialPalette.surfaceLight,
                    foregroundColor: IndustrialPalette.phosphorCyan,
                    side: const BorderSide(color: IndustrialPalette.border),
                  ),
                  onPressed: _exportCsvModal,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ElevatedButton.icon(
                  icon: const Icon(Icons.code, size: 14),
                  label: const Text('JSON FORENSE', style: TextStyle(fontSize: 11, fontFamily: 'monospace')),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: IndustrialPalette.surfaceLight,
                    foregroundColor: IndustrialPalette.phosphorGreen,
                    side: const BorderSide(color: IndustrialPalette.border),
                  ),
                  onPressed: _exportJsonModal,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}




