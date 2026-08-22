// Flutter host Activity; also serves the audio_dashcam/sleep_sensors method channel, sampling the accelerometer (motion) and light sensor for sleep sensing.
package com.ores.sonus_auris

import android.content.Context
import android.content.Intent
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.media.AudioFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.StatFs
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel
import java.io.FileOutputStream
import java.util.Locale
import kotlin.math.abs
import kotlin.math.sqrt

class MainActivity : FlutterActivity() {
    private var activeSpeechRecognizer: SpeechRecognizer? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "audio_dashcam/sleep_sensors"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "sampleSleepSignals" -> {
                    val motion = call.argument<Boolean>("motion") ?: false
                    val ambientLight = call.argument<Boolean>("ambientLight") ?: false
                    sampleSleepSignals(motion, ambientLight, result)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "audio_dashcam/device_storage"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "freeBytes" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("bad_args", "path is required", null)
                    } else {
                        try {
                            result.success(StatFs(path).availableBytes)
                        } catch (error: Exception) {
                            result.error("statfs_failed", error.message, null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "audio_dashcam/stt"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isAvailable" -> result.success(isOnDeviceSpeechAvailable())
                "transcribe" -> {
                    val pcm = call.argument<ByteArray>("pcm")
                    val sampleRate = call.argument<Int>("sampleRate") ?: 16000
                    val channels = call.argument<Int>("channels") ?: 1
                    if (pcm == null || pcm.isEmpty()) {
                        result.error("bad_audio", "PCM audio is required.", null)
                    } else {
                        transcribePcm(pcm, sampleRate, channels, result)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun isOnDeviceSpeechAvailable(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(this)

    /**
     * Feeds the already-captured PCM window to Android's on-device recognizer.
     * API 33 added the ParcelFileDescriptor audio-source contract; older
     * releases fail closed rather than silently opening the microphone or
     * selecting a network-backed recognizer.
     */
    private fun transcribePcm(
        pcm: ByteArray,
        sampleRate: Int,
        channels: Int,
        result: MethodChannel.Result
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.error(
                "offline_pcm_unsupported",
                "Offline transcription of captured audio requires Android 13 or newer.",
                null
            )
            return
        }
        if (!isOnDeviceSpeechAvailable()) {
            result.error(
                "offline_model_unavailable",
                "No on-device speech recognition model is available.",
                null
            )
            return
        }
        if (channels !in 1..2 || sampleRate !in 8000..48000) {
            result.error("bad_audio_format", "Unsupported PCM audio format.", null)
            return
        }

        activeSpeechRecognizer?.cancel()
        activeSpeechRecognizer?.destroy()
        val pipe = ParcelFileDescriptor.createPipe()
        val readSide = pipe[0]
        val writeSide = pipe[1]
        val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
        activeSpeechRecognizer = recognizer
        var finished = false

        fun finish(text: String? = null, errorCode: Int? = null) {
            if (finished) return
            finished = true
            try {
                readSide.close()
            } catch (_: Exception) {
                // Best-effort cleanup only.
            }
            try {
                writeSide.close()
            } catch (_: Exception) {
                // The writer normally closes this first.
            }
            recognizer.destroy()
            if (activeSpeechRecognizer === recognizer) {
                activeSpeechRecognizer = null
            }
            if (errorCode != null) {
                result.error(
                    "offline_recognition_$errorCode",
                    speechErrorMessage(errorCode),
                    null
                )
            } else if (text.isNullOrBlank()) {
                result.success(null)
            } else {
                result.success(mapOf("text" to text.trim()))
            }
        }

        recognizer.setRecognitionListener(
            object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) = Unit
                override fun onBeginningOfSpeech() = Unit
                override fun onRmsChanged(rmsdB: Float) = Unit
                override fun onBufferReceived(buffer: ByteArray?) = Unit
                override fun onEndOfSpeech() = Unit
                override fun onPartialResults(partialResults: Bundle?) = Unit
                override fun onEvent(eventType: Int, params: Bundle?) = Unit

                override fun onError(error: Int) {
                    finish(errorCode = error)
                }

                override fun onResults(results: Bundle?) {
                    val matches = results?.getStringArrayList(
                        SpeechRecognizer.RESULTS_RECOGNITION
                    )
                    finish(text = matches?.firstOrNull())
                }
            }
        )

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
            putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, false)
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, readSide)
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, sampleRate)
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, channels)
            putExtra(
                RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING,
                AudioFormat.ENCODING_PCM_16BIT
            )
        }

        try {
            recognizer.startListening(intent)
            Thread {
                try {
                    FileOutputStream(writeSide.fileDescriptor).use { stream ->
                        stream.write(pcm)
                        stream.flush()
                    }
                } catch (_: Exception) {
                    Handler(Looper.getMainLooper()).post {
                        finish(errorCode = SpeechRecognizer.ERROR_AUDIO)
                    }
                }
            }.start()
        } catch (_: Exception) {
            finish(errorCode = SpeechRecognizer.ERROR_CLIENT)
        }
    }

    private fun speechErrorMessage(code: Int): String = when (code) {
        SpeechRecognizer.ERROR_AUDIO -> "Android could not read the captured audio."
        SpeechRecognizer.ERROR_CLIENT -> "The on-device speech recognizer rejected the request."
        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "Microphone permission is required."
        SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED -> "The device does not support this speech language."
        SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE -> "The on-device speech model is not downloaded."
        SpeechRecognizer.ERROR_NO_MATCH -> "No clear speech was recognized."
        SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "The speech recognizer is busy. Try again."
        SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "No speech was detected in the clip."
        else -> "On-device speech recognition failed (Android error $code)."
    }

    override fun onDestroy() {
        activeSpeechRecognizer?.cancel()
        activeSpeechRecognizer?.destroy()
        activeSpeechRecognizer = null
        super.onDestroy()
    }

    private fun sampleSleepSignals(
        motion: Boolean,
        ambientLight: Boolean,
        result: MethodChannel.Result
    ) {
        val sensorManager = getSystemService(Context.SENSOR_SERVICE) as SensorManager
        val accelerometer = if (motion) {
            sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
        } else {
            null
        }
        val light = if (ambientLight) {
            sensorManager.getDefaultSensor(Sensor.TYPE_LIGHT)
        } else {
            null
        }
        if (accelerometer == null && light == null) {
            result.success(
                mapOf(
                    "sampledAtMillis" to System.currentTimeMillis(),
                    "motionAvailable" to false,
                    "ambientLightAvailable" to false
                )
            )
            return
        }

        var lastAccelerationMagnitude: Double? = null
        var accelerationDeltaSum = 0.0
        var accelerationSamples = 0
        var lightSum = 0.0
        var lightSamples = 0
        var completed = false
        lateinit var listener: SensorEventListener
        listener = object : SensorEventListener {
            override fun onSensorChanged(event: SensorEvent) {
                when (event.sensor.type) {
                    Sensor.TYPE_ACCELEROMETER -> {
                        val x = event.values[0].toDouble()
                        val y = event.values[1].toDouble()
                        val z = event.values[2].toDouble()
                        val magnitude = sqrt(
                            x * x +
                                y * y +
                                z * z
                        )
                        val last = lastAccelerationMagnitude
                        if (last != null) {
                            accelerationDeltaSum += abs(magnitude - last)
                            accelerationSamples += 1
                        }
                        lastAccelerationMagnitude = magnitude
                    }
                    Sensor.TYPE_LIGHT -> {
                        lightSum += event.values[0].toDouble()
                        lightSamples += 1
                    }
                }
            }

            override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
        }

        accelerometer?.let {
            sensorManager.registerListener(listener, it, SensorManager.SENSOR_DELAY_NORMAL)
        }
        light?.let {
            sensorManager.registerListener(listener, it, SensorManager.SENSOR_DELAY_NORMAL)
        }

        Handler(Looper.getMainLooper()).postDelayed({
            if (completed) {
                return@postDelayed
            }
            completed = true
            sensorManager.unregisterListener(listener)
            val averageDelta = if (accelerationSamples > 0) {
                accelerationDeltaSum / accelerationSamples
            } else {
                null
            }
            val stillness = averageDelta?.let {
                (1.0 - (it / 1.25)).coerceIn(0.0, 1.0)
            }
            val ambientLux = if (lightSamples > 0) {
                lightSum / lightSamples
            } else {
                null
            }
            result.success(
                mapOf(
                    "sampledAtMillis" to System.currentTimeMillis(),
                    "motionAvailable" to (accelerometer != null && stillness != null),
                    "motionStillnessScore" to stillness,
                    "ambientLightAvailable" to (light != null && ambientLux != null),
                    "ambientLux" to ambientLux
                )
            )
        }, 750L)
    }
}
