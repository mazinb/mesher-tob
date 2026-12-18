package app.hermes.android.vm

import android.Manifest
import android.content.Intent
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.hermes.android.core.AppContext
import app.hermes.android.core.AppScope
import app.hermes.android.core.Haptics
import app.hermes.android.core.PermissionBroker
import app.hermes.android.core.ServerSettings
import kotlinx.coroutines.launch
import java.util.Locale

/**
 * On-device voice: dictation into the composer, read-aloud for replies, and a hands-free
 * conversation mode (listen → send after a pause → speak the reply → listen again).
 */
object Voice {
    var isListening by mutableStateOf(false)
    var isStarting by mutableStateOf(false)
        private set
    var isSpeaking by mutableStateOf(false)
    var transcript by mutableStateOf("")
    var conversationMode by mutableStateOf(false)
    private var _readAloud = mutableStateOf(ServerSettings.readAloud)
    var readAloud: Boolean
        get() = _readAloud.value
        set(v) { _readAloud.value = v; ServerSettings.readAloud = v }
    var error by mutableStateOf<String?>(null)

    private var listenGeneration = 0
    private var recognizer: SpeechRecognizer? = null
    private var onFinished: ((String) -> Unit)? = null
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var onSpokenDone: (() -> Unit)? = null
    private var speechGeneration = 0
    private var currentUtterance: String? = null
    private var pendingSpeech: Pair<String, (() -> Unit)?>? = null

    suspend fun startListening(autoStopAfterPause: Boolean, partial: (String) -> Unit, finished: (String) -> Unit) {
        if (isListening || isStarting) return
        val attempt = ++listenGeneration
        stopSpeaking()
        isStarting = true
        error = null
        val granted = try {
            PermissionBroker.request(Manifest.permission.RECORD_AUDIO)
        } catch (e: kotlinx.coroutines.CancellationException) {
            if (attempt == listenGeneration) cancelListening()
            throw e
        } catch (_: Exception) {
            if (attempt == listenGeneration) failListening("Couldn't request microphone access. Try again.")
            return
        }
        if (attempt != listenGeneration) return
        if (!granted) {
            failListening("Allow the microphone for Hermes in Android Settings.")
            return
        }
        try {
            if (!SpeechRecognizer.isRecognitionAvailable(AppContext.app)) {
                failListening("Speech recognition isn't available on this phone.")
                return
            }
            val r = SpeechRecognizer.createSpeechRecognizer(AppContext.app)
            recognizer = r
            transcript = ""
            onFinished = finished
            r.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onEvent(eventType: Int, params: Bundle?) {}
                override fun onError(code: Int) {
                    if (recognizer !== r || attempt != listenGeneration) return
                    failListening("Speech recognition stopped. Check your draft before sending.")
                }
                override fun onPartialResults(b: Bundle?) {
                    if (recognizer !== r || attempt != listenGeneration) return
                    val t = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: return
                    transcript = t
                    partial(t)
                }
                override fun onResults(b: Bundle?) {
                    if (recognizer !== r || attempt != listenGeneration) return
                    transcript = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()
                    if (transcript.isNotBlank()) partial(transcript)
                    finishListening()
                }
            })
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
                if (!autoStopAfterPause) {
                    putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 4000L)
                    putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 4000L)
                }
            }
            isStarting = false
            isListening = true
            r.startListening(intent)
            Haptics.soft()
        } catch (e: Exception) {
            android.util.Log.w("MesherVoice", "Microphone startup failed: " + e.javaClass.simpleName)
            failListening("Couldn't start the microphone. Check your audio connection and try again.")
        }
    }

    private fun failListening(message: String) {
        cancelListening()
        error = message
    }

    fun cancelListening() {
        ++listenGeneration
        conversationMode = false
        isStarting = false
        isListening = false
        onFinished = null
        releaseRecognizer(cancel = true)
    }

    private fun releaseRecognizer(cancel: Boolean) {
        val previous = recognizer
        recognizer = null
        if (cancel) try { previous?.cancel() } catch (_: Exception) {}
        try { previous?.destroy() } catch (_: Exception) {}
    }

    fun stopListening() {
        if (isStarting) { cancelListening(); return }
        if (!isListening) return
        try { recognizer?.stopListening() } catch (_: Exception) {
            failListening("The microphone stopped unexpectedly. Check your draft.")
            return
        }
        finishListening()
    }

    private fun finishListening() {
        if (!isListening) return
        isListening = false
        ++listenGeneration
        val done = onFinished
        onFinished = null
        releaseRecognizer(cancel = false)
        done?.invoke(transcript.trim())
    }

    fun speak(text: String, then: (() -> Unit)? = null) {
        if (isStarting || isListening) return
        val clean = plain(text)
        if (clean.isEmpty()) { then?.invoke(); return }
        stopSpeaking()
        val engine = tts
        if (engine == null || !ttsReady) {
            pendingSpeech = clean to then
            if (engine == null) {
                try {
                    tts = TextToSpeech(AppContext.app) { status ->
                        AppScope.launch {
                            // An initialization callback can arrive before the constructor returns.
                            kotlinx.coroutines.yield()
                            try {
                                val ready = tts
                                ttsReady = status == TextToSpeech.SUCCESS && ready != null
                                if (!ttsReady || ready == null) {
                                    playbackUnavailable()
                                    return@launch
                                }
                                val result = ready.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                                    override fun onStart(utteranceId: String?) {}
                                    override fun onDone(utteranceId: String?) { AppScope.launch { spoken(utteranceId, false) } }
                                    @Deprecated("Deprecated in Java")
                                    override fun onError(utteranceId: String?) { AppScope.launch { spoken(utteranceId, true) } }
                                })
                                if (result != TextToSpeech.SUCCESS) playbackUnavailable()
                                else pendingSpeech?.let { (t, cb) -> pendingSpeech = null; speak(t, cb) }
                            } catch (_: Exception) {
                                playbackUnavailable()
                            }
                        }
                    }
                } catch (_: Exception) {
                    playbackUnavailable()
                }
            }
            return
        }
        onSpokenDone = then
        isSpeaking = true
        val id = "hermes-reply-" + (++speechGeneration)
        currentUtterance = id
        try {
            if (engine.speak(clean, TextToSpeech.QUEUE_FLUSH, null, id) != TextToSpeech.SUCCESS) spoken(id, true)
        } catch (_: Exception) {
            spoken(id, true)
        }
    }

    private fun playbackUnavailable() {
        val hadPending = pendingSpeech != null
        pendingSpeech = null
        ttsReady = false
        val previous = tts
        tts = null
        try { previous?.shutdown() } catch (_: Exception) {}
        if (hadPending) {
            conversationMode = false
            error = "Text-to-speech isn't available on this phone."
        }
    }

    private fun spoken(id: String?, failed: Boolean) {
        if (id == null || id != currentUtterance) return
        currentUtterance = null
        isSpeaking = false
        val next = onSpokenDone
        onSpokenDone = null
        if (failed) {
            conversationMode = false
            error = "Voice playback stopped. Tap the microphone to try again."
        } else next?.invoke()
    }

    fun stopSpeaking() {
        pendingSpeech = null
        currentUtterance = null
        try { tts?.stop() } catch (_: Exception) {}
        isSpeaking = false
        onSpokenDone = null
    }

    /** Markdown → speakable text (drop code blocks, links' URLs, symbols). */
    fun plain(md: String): String {
        var s = md.replace(Regex("```[\\s\\S]*?```"), " (code omitted) ")
        s = s.replace(Regex("\\[([^\\]]+)\\]\\([^)]+\\)"), "$1")
        s = s.replace(Regex("[*_`#>|]"), "")
        return s.trim()
    }
}
