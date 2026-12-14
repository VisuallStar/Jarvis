import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:permission_handler/permission_handler.dart';

import 'edge_tts_service.dart';
import 'settings_service.dart';

/// Voice interaction: native continuous speech-to-text for commands,
/// and high-quality studio text-to-speech for vocal responses.
class VoiceService {
  VoiceService._() {
    _initNativeSpeechChannel();
  }
  static final VoiceService instance = VoiceService._();

  static const MethodChannel _nativeSpeechChannel =
      MethodChannel('com.privateagent/speech');
  final FlutterTts _tts = FlutterTts();

  bool _speechReady = false;
  bool _ttsReady = false;
  bool _listening = false;
  Completer<void>? _speakCompleter;
  Future<bool>? _micPermissionFuture;

  final ValueNotifier<bool> isSpeaking = ValueNotifier<bool>(false);
  final ValueNotifier<double> soundLevel = ValueNotifier<double>(0.0);
  final ValueNotifier<double> normalizedSoundLevel = ValueNotifier<double>(0.0);
  final ValueNotifier<bool> isSpeechDetected = ValueNotifier<bool>(false);
  final ValueNotifier<bool> listeningNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<String> speechStatus = ValueNotifier<String>('');
  final ValueNotifier<String?> lastError = ValueNotifier<String?>(null);

  void Function(bool isListening)? onListeningChanged;
  void Function(String status)? onSpeechStatus;
  void Function(double level)? onSoundLevelChange;
  void Function(String words, bool isFinal, List<String> candidates)? onSpeechResult;

  bool get isListening => _listening;
  bool get isAvailable => _speechReady;

  /// Normalizes Android `SpeechRecognizer.onRmsChanged` (typically -2..10 dB,
  /// or negative dBFS on some OEMs) into a 0.0..1.0 visualizer amplitude.
  static double normalizeSoundLevel(double rmsdB) {
    if (rmsdB.isNaN || rmsdB.isInfinite) return 0.0;
    if (rmsdB < -2.5) {
      return ((rmsdB + 60.0) / 58.0).clamp(0.0, 1.0);
    }
    return ((rmsdB + 0.8) / 10.8).clamp(0.0, 1.0);
  }

  static String describeSpeechError(String rawError) {
    switch (rawError.trim()) {
      case '1':
        return 'Network timeout';
      case '2':
        return 'Network error';
      case '3':
        return 'Audio recording error';
      case '4':
        return 'Speech server error';
      case '5':
        return 'Speech client error';
      case '6':
        return 'Speech timeout';
      case '7':
        return 'No speech match';
      case '8':
        return 'Recognizer busy';
      case '9':
        return 'Microphone permission denied';
      case '10':
        return 'Too many requests';
      case '11':
        return 'Server disconnected';
      case '12':
        return 'Language not supported';
      case '13':
        return 'Language unavailable';
      case '14':
        return 'Recognition support check failed';
      default:
        return rawError.isEmpty ? 'Unknown speech error' : rawError;
    }
  }

  void _updateSoundLevel(double level) {
    soundLevel.value = level;
    final target = normalizeSoundLevel(level);
    final prev = normalizedSoundLevel.value;
    final smoothed = target >= prev
        ? (prev * 0.25 + target * 0.75)
        : (prev * 0.65 + target * 0.35);
    final clamped = smoothed < 0.01 ? 0.0 : smoothed.clamp(0.0, 1.0);
    normalizedSoundLevel.value = clamped;
    onSoundLevelChange?.call(clamped);
  }

  void _resetSoundLevel() {
    soundLevel.value = 0.0;
    normalizedSoundLevel.value = 0.0;
    onSoundLevelChange?.call(0.0);
  }

  void _initNativeSpeechChannel() {
    _nativeSpeechChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onSpeechResult':
          final args = call.arguments as Map?;
          final text = (args?['text'] ?? '').toString();
          final isFinal = args?['isFinal'] == true;
          final candidates = (args?['candidates'] as List?)
                  ?.map((e) => e.toString())
                  .toList() ??
              (text.isNotEmpty ? [text] : <String>[]);
          debugPrint(
            '[VoiceService] onSpeechResult: "$text" (isFinal: $isFinal, candidates: ${candidates.length})',
          );
          if (text.isNotEmpty && !isFinal) {
            isSpeechDetected.value = true;
          } else if (isFinal) {
            isSpeechDetected.value = false;
          }
          if (text.isNotEmpty || candidates.isNotEmpty || isFinal) {
            onSpeechResult?.call(text, isFinal, candidates);
          }
          break;
        case 'onSpeechStatus':
          final status = call.arguments.toString();
          debugPrint('[VoiceService] status: $status');
          speechStatus.value = status;
          onSpeechStatus?.call(status);
          if (status == 'listening') {
            lastError.value = null;
            _listening = true;
            listeningNotifier.value = true;
            onListeningChanged?.call(true);
          } else if (status == 'speechDetected') {
            isSpeechDetected.value = true;
          } else if (status == 'endOfSpeech') {
            isSpeechDetected.value = false;
          } else if (status == 'notListening') {
            isSpeechDetected.value = false;
            _resetSoundLevel();
            _listening = false;
            listeningNotifier.value = false;
            onListeningChanged?.call(false);
          } else if (status.startsWith('error:')) {
            final code = status.substring(6);
            final desc = describeSpeechError(code);
            debugPrint('[VoiceService] Speech error ($status): $desc');
            lastError.value = desc;
            isSpeechDetected.value = false;
            _resetSoundLevel();
            if (code == '9') {
              _listening = false;
              listeningNotifier.value = false;
              onListeningChanged?.call(false);
            }
          }
          break;
        case 'onSoundLevel':
          final level = (call.arguments as num?)?.toDouble() ?? 0.0;
          _updateSoundLevel(level);
          break;
      }
    });
  }

  Future<bool> _ensureMicPermission() async {
    final inFlight = _micPermissionFuture;
    if (inFlight != null) return inFlight;

    final future = () async {
      try {
        if (await Permission.microphone.isGranted) return true;
        final status = await Permission.microphone.request();
        if (!status.isGranted) {
          lastError.value = 'Microphone permission denied';
          debugPrint('[VoiceService] Microphone permission denied ($status)');
        }
        return status.isGranted;
      } catch (e) {
        // Gracefully allow mock/headless testing environments where permission channel is unmocked
        debugPrint('[VoiceService] Permission check fallback (test/headless): $e');
        return true;
      } finally {
        _micPermissionFuture = null;
      }
    }();
    _micPermissionFuture = future;
    return future;
  }

  Future<bool> initSpeech() async {
    if (!await _ensureMicPermission()) {
      _speechReady = false;
      return false;
    }
    if (_speechReady) return true;
    try {
      final available =
          await _nativeSpeechChannel.invokeMethod<bool>('isAvailable') ?? true;
      _speechReady = available;
      if (!available) {
        lastError.value = 'Speech recognition unavailable on device';
        debugPrint('[VoiceService] Speech recognition unavailable on device');
      }
    } catch (e) {
      debugPrint('[VoiceService] initSpeech channel fallback: $e');
      _speechReady = true;
    }
    return _speechReady;
  }

  Future<void> initTts({String? voiceProfile}) async {
    final profile = voiceProfile ?? SettingsService.instance.jarvisVoice;
    try {
      switch (profile) {
        case 'friday':
          await _tts.setLanguage('en-IE');
          await _tts.setPitch(1.05);
          await _tts.setSpeechRate(0.52);
          break;
        case 'stark':
          await _tts.setLanguage('en-US');
          await _tts.setPitch(0.95);
          await _tts.setSpeechRate(0.55);
          break;
        case 'kip':
          await _tts.setLanguage('en-GB');
          await _tts.setPitch(0.78);
          await _tts.setSpeechRate(0.48);
          break;
        case 'cortana':
          await _tts.setLanguage('en-US');
          await _tts.setPitch(1.10);
          await _tts.setSpeechRate(0.52);
          break;
        case 'paul':
        default:
          await _tts.setLanguage('en-GB');
          await _tts.setPitch(0.86);
          await _tts.setSpeechRate(0.48);

          try {
            final dynamic voices = await _tts.getVoices;
            if (voices is List && voices.isNotEmpty) {
              for (final v in voices) {
                if (v is Map) {
                  final name = (v['name'] ?? '').toString().toLowerCase();
                  final locale = (v['locale'] ?? '').toString().toLowerCase();
                  if (locale.contains('en-gb') || locale.contains('en_gb')) {
                    if (name.contains('gbd') ||
                        name.contains('gbb') ||
                        name.contains('male') ||
                        name.contains('-r-') ||
                        name.contains('language') && name.contains('b')) {
                      await _tts.setVoice({
                        'name': v['name'].toString(),
                        'locale': v['locale'].toString(),
                      });
                      break;
                    }
                  }
                }
              }
            }
          } catch (_) {}
          break;
      }

      await _tts.awaitSpeakCompletion(true);

      _tts.setStartHandler(() {
        isSpeaking.value = true;
      });
      _tts.setCompletionHandler(() {
        isSpeaking.value = false;
        if (_speakCompleter != null && !_speakCompleter!.isCompleted) {
          _speakCompleter!.complete();
        }
      });
      _tts.setErrorHandler((_) {
        isSpeaking.value = false;
        if (_speakCompleter != null && !_speakCompleter!.isCompleted) {
          _speakCompleter!.complete();
        }
      });
      _tts.setCancelHandler(() {
        isSpeaking.value = false;
        if (_speakCompleter != null && !_speakCompleter!.isCompleted) {
          _speakCompleter!.complete();
        }
      });

      _ttsReady = true;
    } catch (_) {
      try {
        await _tts.setLanguage('en-US');
        _ttsReady = true;
      } catch (_) {
        _ttsReady = false;
      }
    }
  }

  /// Forces re-initialization of TTS with a new voice profile.
  Future<void> reconfigureVoice([String? profile]) async {
    _ttsReady = false;
    await initTts(voiceProfile: profile);
  }

  /// Starts native speech recognition (single-shot unless [continuous] is true).
  /// [onResult] receives primary recognized words, isFinal, and N-best candidates.
  Future<bool> startListening({
    required void Function(String words, bool isFinal, List<String> candidates) onResult,
    bool continuous = false,
    bool manual = false,
  }) async {
    if (!await initSpeech()) return false;
    onSpeechResult = onResult;
    if (_listening && continuous && !manual) {
      // Already running continuous listening loop
      return true;
    }
    if (manual) {
      lastError.value = null;
    }
    try {
      final started = await _nativeSpeechChannel.invokeMethod<bool>(
            'startListening',
            {
              'continuous': continuous,
              'manual': manual,
            },
          ) ??
          true;
      if (!started) {
        debugPrint('[VoiceService] Native startListening returned false');
        lastError.value ??= 'Microphone or speech service unavailable';
        _speechReady = false;
        _listening = false;
        listeningNotifier.value = false;
        onListeningChanged?.call(false);
        return false;
      }
      _listening = true;
      listeningNotifier.value = true;
      onListeningChanged?.call(true);
      return true;
    } catch (e) {
      debugPrint('[VoiceService] startListening error: $e');
      lastError.value = 'Speech start error: $e';
      _listening = false;
      listeningNotifier.value = false;
      onListeningChanged?.call(false);
      return false;
    }
  }

  /// Notifies the native audio engine that media/music playback has started
  /// so that speech recognition yields audio focus to YouTube/Spotify.
  Future<void> notifyMediaPlaybackStarted({Duration duration = const Duration(seconds: 45)}) async {
    try {
      await _nativeSpeechChannel.invokeMethod('notifyMediaStarted', {
        'durationMs': duration.inMilliseconds,
      });
    } catch (_) {}
  }

  /// Stops speech recognition immediately.
  Future<void> stopListening() async {
    _listening = false;
    isSpeechDetected.value = false;
    _resetSoundLevel();
    listeningNotifier.value = false;
    onListeningChanged?.call(false);
    try {
      await _nativeSpeechChannel.invokeMethod('stopListening');
    } catch (e) {
      debugPrint('[VoiceService] stopListening error: $e');
    }
  }

  /// Sanitizes text so speech synthesizers pronounce acronyms like Jarvis naturally
  /// instead of spelling out letters like "J dot A dot R dot V dot I dot S".
  String sanitizeForSpeech(String text) {
    return text
        .replaceAll(RegExp(r'J\.A\.R\.V\.I\.S\.?', caseSensitive: false), 'Jarvis')
        .replaceAll(RegExp(r'\bJ\.A\.R\.V\.I\.S\b', caseSensitive: false), 'Jarvis')
        .replaceAll(RegExp(r'J\s*\.\s*A\s*\.\s*R\s*\.\s*V\s*\.\s*I\s*\.\s*S\.?', caseSensitive: false), 'Jarvis')
        .replaceAll(RegExp(r'\bJARVIS\b'), 'Jarvis')
        .replaceAll('*', '')
        .replaceAll('#', '')
        .replaceAll('`', '')
        .replaceAll(RegExp(r'[\r\n]+'), ' ')
        .trim();
  }

  Future<void> speak(String text) async {
    final clean = sanitizeForSpeech(text);
    if (clean.isEmpty) return;

    // Temporarily pause microphone while speaking to eliminate echo and feedback
    final wasListening = _listening;
    if (wasListening) {
      await stopListening();
    }

    await stopSpeaking();
    isSpeaking.value = true;

    try {
      // 1. Try Ultra-Realistic Studio Neural Voice if enabled
      if (SettingsService.instance.useNeuralVoice) {
        try {
          final played = await EdgeTtsService.instance.speak(clean);
          if (played) {
            return;
          }
        } catch (e) {
          debugPrint('[VoiceService] Neural voice error, falling back to local TTS: $e');
        }
      }

      // 2. Fall back to local FlutterTts (offline safe)
      await initTts();
      if (!_ttsReady) {
        return;
      }
      try {
        _speakCompleter = Completer<void>();
        await _tts.speak(clean);
        // Wait for audio synthesis and speaker playback to finish completely
        await _speakCompleter?.future;
      } catch (_) {
      } finally {
        _speakCompleter = null;
      }
    } finally {
      isSpeaking.value = false;
    }
  }

  Future<void> stopSpeaking() async {
    try {
      await EdgeTtsService.instance.stop();
      await _tts.stop();
      isSpeaking.value = false;
      if (_speakCompleter != null && !_speakCompleter!.isCompleted) {
        _speakCompleter!.complete();
      }
    } catch (_) {}
  }
}
