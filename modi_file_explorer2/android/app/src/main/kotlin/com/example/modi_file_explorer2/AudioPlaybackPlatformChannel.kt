package com.example.modi_file_explorer2

import android.content.ComponentName
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executor

class AudioPlaybackPlatformChannel(
	private val context: Context,
	binaryMessenger: BinaryMessenger,
	private val onAudioPlaybackStarting: () -> Unit = {},
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
	private val mainExecutor = Executor { command ->
		android.os.Handler(context.mainLooper).post(command)
	}

	private fun getArtwork(call: MethodCall, result: MethodChannel.Result) {
		val path = call.arguments as? String
		if (path.isNullOrBlank()) {
			result.error("INVALID_ARGUMENT", "An audio file path is required", null)
			return
		}
		artworkExecutor.execute {
			val retriever = MediaMetadataRetriever()
			try {
				val file = File(path)
				if (!file.isFile) {
					result.success(null)
					return@execute
				}
				retriever.setDataSource(path)
				result.success(retriever.embeddedPicture)
			} catch (error: Exception) {
				Log.w(TAG, "Could not read embedded audio artwork from $path", error)
				result.success(null)
			} finally {
				retriever.release()
			}
		}
	}

	private fun getDuration(call: MethodCall, result: MethodChannel.Result) {
		val path = call.arguments as? String
		if (path.isNullOrBlank()) {
			result.error("INVALID_ARGUMENT", "An audio file path is required", null)
			return
		}
		artworkExecutor.execute {
			val retriever = MediaMetadataRetriever()
			try {
				if (!File(path).isFile) {
					result.success(null)
					return@execute
				}
				retriever.setDataSource(path)
				result.success(
					retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
						?.toLongOrNull(),
				)
			} catch (error: Exception) {
				Log.w(TAG, "Could not read audio duration from $path", error)
				result.success(null)
			} finally {
				retriever.release()
			}
		}
	}

	private val positionHandler = android.os.Handler(context.mainLooper)
	private val artworkExecutor = Executors.newSingleThreadExecutor()
	private val positionUpdate = object : Runnable {
		override fun run() {
			controller?.let { emitState(it) }
			if (eventSink != null) {
				positionHandler.postDelayed(this, POSITION_UPDATE_INTERVAL_MS)
			}
		}
	}

	fun onNotificationTapped() {
		pendingNotificationTap = true
		controller?.let { emitState(it, notificationTapped = true) }
			?: eventSink?.success(mapOf("notificationTapped" to true))
		pendingNotificationTap = false
	}
	private val methods = MethodChannel(binaryMessenger, METHOD_CHANNEL)
	private val events = EventChannel(binaryMessenger, EVENT_CHANNEL)
	private var controllerFuture: ListenableFuture<MediaController>? = null
	private var controller: MediaController? = null
	private var eventSink: EventChannel.EventSink? = null
	private var lastError: String? = null
	private var pendingNotificationTap =
		(context as? android.app.Activity)?.intent
			?.getBooleanExtra(EXTRA_OPEN_AUDIO_TAB, false) == true
	private val stopReceiver = object : BroadcastReceiver() {
		override fun onReceive(context: Context?, intent: Intent?) {
			eventSink?.success(mapOf("isStopped" to true))
		}
	}

	init {
		methods.setMethodCallHandler(this)
		events.setStreamHandler(this)
		ContextCompat.registerReceiver(
			context,
			stopReceiver,
			IntentFilter(ACTION_STOPPED),
			ContextCompat.RECEIVER_NOT_EXPORTED,
		)
	}

	fun dispose() {
		artworkExecutor.shutdownNow()
		releaseController()
		context.unregisterReceiver(stopReceiver)
		methods.setMethodCallHandler(null)
		events.setStreamHandler(null)
	}

	override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
		when (call.method) {
			"playQueue" -> playQueue(call, result)
			"getArtwork" -> getArtwork(call, result)
			"getDuration" -> getDuration(call, result)
			"getMediaVolume" -> {
				val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
				val maximum = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
				result.success(
					audioManager.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() /
						maximum.coerceAtLeast(1),
				)
			}
			"setMediaVolume" -> {
				val volume = (call.arguments as? Number)?.toFloat()
				if (volume == null || !volume.isFinite() || volume !in 0f..1f) {
					result.error("INVALID_ARGUMENT", "Media volume must be between 0 and 1", null)
				} else {
					val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
					val maximum = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
					val target = (volume * maximum).toInt().coerceIn(0, maximum)
					audioManager.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
					result.success(null)
				}
			}
			"getPlaybackState" -> withController(result) { mediaController ->
				result.success(playbackState(mediaController))
			}
			"togglePlayback" -> withController(result) { mediaController ->
				if (mediaController.isPlaying) {
					mediaController.pause()
				} else {
					mediaController.play()
				}
				result.success(null)
			}
			"seekTo" -> withController(result) { mediaController ->
				val position = (call.arguments as? Number)?.toLong()
				if (position == null || position < 0L) {
					result.error("INVALID_ARGUMENT", "A non-negative seek position is required", null)
				} else {
					mediaController.seekTo(position)
					result.success(null)
				}
			}
			"setRepeatMode" -> withController(result) { mediaController ->
				val repeatMode = (call.arguments as? Number)?.toInt()
				if (repeatMode == null || repeatMode !in 0..2) {
					result.error("INVALID_ARGUMENT", "Repeat mode must be 0, 1, or 2", null)
				} else {
					mediaController.repeatMode = repeatMode
					emitState(mediaController)
					result.success(null)
				}
			}
			"setPlaybackSpeed" -> withController(result) { mediaController ->
				val speed = (call.arguments as? Number)?.toFloat()
				if (speed == null || !speed.isFinite() || speed !in 0.5f..2f) {
					result.error("INVALID_ARGUMENT", "Playback speed must be between 0.5x and 2x", null)
				} else {
					mediaController.setPlaybackSpeed(speed)
					emitState(mediaController)
					result.success(null)
				}
			}
			"setVolume" -> withController(result) { mediaController ->
				val volume = (call.arguments as? Number)?.toFloat()
				if (volume == null || !volume.isFinite() || volume !in 0f..1f) {
					result.error("INVALID_ARGUMENT", "Volume must be between 0 and 1", null)
				} else {
					mediaController.volume = volume
					emitState(mediaController)
					result.success(null)
				}
			}
			"skipPrevious" -> withController(result) { mediaController ->
				if (mediaController.currentPosition > PREVIOUS_RESTART_THRESHOLD_MS ||
					!mediaController.hasPreviousMediaItem()
				) {
					mediaController.seekTo(0L)
				} else {
					mediaController.seekToPreviousMediaItem()
				}
				result.success(null)
			}
			"skipNext" -> withController(result) { mediaController ->
				if (mediaController.hasNextMediaItem()) {
					mediaController.seekToNextMediaItem()
				}
				result.success(null)
			}
			"renameQueuedTrack" -> renameQueuedTrack(call, result)
			"removeQueuedTrack" -> removeQueuedTrack(call, result)
			"stopPlayback" -> stopPlayback(result)
			"stopForVideo" -> {
				stopPlaybackForVideo()
				result.success(null)
			}
			else -> result.notImplemented()
		}
	}

	override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
		eventSink = events
		controller?.let { emitState(it, notificationTapped = pendingNotificationTap) }
		positionHandler.removeCallbacks(positionUpdate)
		positionHandler.post(positionUpdate)
		if (pendingNotificationTap) {
			pendingNotificationTap = false
		}
	}

	override fun onCancel(arguments: Any?) {
		eventSink = null
		positionHandler.removeCallbacks(positionUpdate)
	}

	private fun playQueue(call: MethodCall, result: MethodChannel.Result) {
		val arguments = call.arguments as? Map<*, *>
		val rawTracks = arguments?.get("tracks") as? List<*>
		val currentIndex = (arguments?.get("currentIndex") as? Number)?.toInt()
		val mode = arguments?.get("mode") as? String ?: "folder"
		val preservePlayback = arguments?.get("preservePlayback") as? Boolean ?: false
		val modeLabel = when (mode) {
			"singleTrack" -> "This audio"
			"playlist" -> "Playlist"
			else -> "All in folder"
		}
		if (rawTracks.isNullOrEmpty() || currentIndex == null ||
			currentIndex !in rawTracks.indices
		) {
			result.error("INVALID_ARGUMENT", "An audio track list and current index are required", null)
			return
		}

		val items = rawTracks.mapIndexed { index, raw ->
			val track = raw as? Map<*, *>
			val path = track?.get("path") as? String
			val title = track?.get("title") as? String
			val folder = track?.get("folder") as? String
			if (path.isNullOrBlank() || title.isNullOrBlank() || folder.isNullOrBlank()) {
				result.error("INVALID_ARGUMENT", "Audio track $index is incomplete", null)
				return
			}
			MediaItem.Builder()
				.setMediaId(path)
				.setUri(Uri.fromFile(File(path)))
				.setMediaMetadata(
					MediaMetadata.Builder()
						.setTitle(title)
						.setArtist("$folder · $modeLabel")
						.setAlbumArtist(folder)
						.setAlbumTitle(modeLabel)
						.build(),
				)
				.build()
		}

		withController(result) { mediaController ->
			onAudioPlaybackStarting()
			AudioPlaybackService.instance?.let { service ->
				if (service.isVideoPlayback) service.stopVideoPlayback()
				service.switchToAudioPlayback()
			}
			lastError = null
			val previousPath = mediaController.currentMediaItem
				?.localConfiguration?.uri?.path
			if (preservePlayback &&
				previousPath == items[currentIndex].localConfiguration?.uri?.path
			) {
				val sameQueue = mediaController.mediaItemCount == items.size &&
					items.indices.all { index ->
						mediaController.getMediaItemAt(index).localConfiguration?.uri?.path ==
							items[index].localConfiguration?.uri?.path
					}
				val currentMode = when (
					mediaController.currentMediaItem?.mediaMetadata?.albumTitle?.toString()
				) {
					"This audio" -> "singleTrack"
					"Playlist" -> "playlist"
					else -> "folder"
				}
				if (sameQueue && currentMode == mode) {
					result.success(null)
					return@withController
				}
				val selectedIndex = items.indexOfFirst {
					it.localConfiguration?.uri?.path == previousPath
				}
				val existingIndex = (0 until mediaController.mediaItemCount)
					.firstOrNull {
						mediaController.getMediaItemAt(it).localConfiguration?.uri?.path ==
							previousPath
					}
				if (selectedIndex >= 0 && existingIndex != null) {
					for (index in mediaController.mediaItemCount - 1 downTo 0) {
						if (index != existingIndex) mediaController.removeMediaItem(index)
					}
					mediaController.replaceMediaItem(0, items[selectedIndex])
					if (selectedIndex > 0) {
						mediaController.addMediaItems(0, items.subList(0, selectedIndex))
					}
					if (selectedIndex + 1 < items.size) {
						mediaController.addMediaItems(
							mediaController.mediaItemCount,
							items.subList(selectedIndex + 1, items.size),
						)
					}
					result.success(null)
					return@withController
				}
			}
			Log.i(
				TAG,
				"Replacing audio queue: previous=$previousPath, " +
					"selected=${items[currentIndex].localConfiguration?.uri?.path}, " +
					"mode=$mode, preservePlayback=$preservePlayback",
			)
			mediaController.pause()
			mediaController.clearMediaItems()
			mediaController.setMediaItems(items, currentIndex, 0L)
			mediaController.prepare()
			mediaController.play()
			result.success(null)
		}
	}

	fun startVideoPlayback(
		arguments: Map<*, *>,
		surface: android.view.Surface,
		onPlayerReady: (ExoPlayer) -> Unit,
		result: MethodChannel.Result,
	) {
		val rawQueue = arguments["queue"] as? List<*>
		val currentIndex = (arguments["currentIndex"] as? Number)?.toInt()
		val position = (arguments["positionMilliseconds"] as? Number)?.toLong()
		val speed = (arguments["speed"] as? Number)?.toFloat()
		val volume = (arguments["volume"] as? Number)?.toFloat()
		val shouldPlay = arguments["shouldPlay"] as? Boolean
		val playNextAutomatically = arguments["playNextAutomatically"] as? Boolean
		val pauseAtNextStart = arguments["pauseAtNextStart"] as? Boolean
		if (
			rawQueue.isNullOrEmpty() ||
			currentIndex == null ||
			currentIndex !in rawQueue.indices ||
			position == null ||
			speed == null ||
			volume == null ||
			shouldPlay == null ||
			playNextAutomatically == null ||
			pauseAtNextStart == null
		) {
			result.error("INVALID_ARGUMENT", "Background video playback settings are incomplete", null)
			return
		}

		val mediaItems = mutableListOf<MediaItem>()
		for ((index, rawItem) in rawQueue.withIndex()) {
			val item = rawItem as? Map<*, *>
			val path = item?.get("path") as? String
			val title = item?.get("title") as? String
			if (path.isNullOrBlank() || title.isNullOrBlank()) {
				result.error("INVALID_ARGUMENT", "Video queue item $index is incomplete", null)
				return
			}
			mediaItems.add(videoMediaItem(path, title))
		}

		withController(result) { _ ->
			try {
				val service = AudioPlaybackService.instance
					?: throw IllegalStateException("The media playback service is unavailable")
				val sharedPlayer = service.startVideoPlayback(
					mediaItems = mediaItems,
					currentIndex = currentIndex,
					positionMilliseconds = position,
					shouldPlay = shouldPlay,
					playNextAutomatically = playNextAutomatically,
					pauseAtNextStart = pauseAtNextStart,
					speed = speed,
					volume = volume,
					surface = surface,
				)
				onPlayerReady(sharedPlayer)
				result.success(null)
			} catch (error: Exception) {
				result.error(
					"VIDEO_BACKGROUND_PLAYBACK_FAILED",
					error.message ?: "Could not enable background playback",
					null,
				)
			}
		}
	}

	fun stopVideoPlayback() {
		AudioPlaybackService.instance?.stopVideoPlayback()
		controller?.let { emitState(it) }
	}

	fun stopPlaybackForVideo() {
		AudioPlaybackService.instance?.stopPlaybackForVideo()
		controller?.let { emitState(it) }
	}

	private fun stopPlayback(result: MethodChannel.Result) {
		val activeController = controller
		if (activeController == null) {
			result.success(null)
			return
		}
		activeController.stop()
		activeController.clearMediaItems()
		emitState(activeController, isStopped = true)
		releaseController()
		context.stopService(android.content.Intent(context, AudioPlaybackService::class.java))
		result.success(null)
	}

	private fun renameQueuedTrack(call: MethodCall, result: MethodChannel.Result) {
		val arguments = call.arguments as? Map<*, *>
		val path = arguments?.get("path") as? String
		val title = arguments?.get("title") as? String
		val folder = arguments?.get("folder") as? String
		if (path.isNullOrBlank() || title.isNullOrBlank() || folder.isNullOrBlank()) {
			result.error("INVALID_ARGUMENT", "A renamed audio track is incomplete", null)
			return
		}
		withController(result) { mediaController ->
			val index = (0 until mediaController.mediaItemCount).firstOrNull {
				mediaController.getMediaItemAt(it).localConfiguration?.uri?.path == path
			}
			if (index != null) {
				val existing = mediaController.getMediaItemAt(index)
				val mode = existing.mediaMetadata.albumTitle?.toString() ?: "All in folder"
				val replacement = MediaItem.Builder()
					.setMediaId(existing.mediaId)
					.setUri(Uri.fromFile(File(path)))
					.setMediaMetadata(
						MediaMetadata.Builder()
							.setTitle(title)
							.setArtist("$folder · $mode")
							.setAlbumArtist(folder)
							.setAlbumTitle(mode)
							.build(),
					)
					.build()
				mediaController.replaceMediaItem(index, replacement)
			}
			result.success(null)
		}
	}

	private fun removeQueuedTrack(call: MethodCall, result: MethodChannel.Result) {
		val path = call.arguments as? String
		if (path.isNullOrBlank()) {
			result.error("INVALID_ARGUMENT", "An audio track path is required", null)
			return
		}
		withController(result) { mediaController ->
			val index = (0 until mediaController.mediaItemCount).firstOrNull {
				mediaController.getMediaItemAt(it).localConfiguration?.uri?.path == path
			}
			if (index != null) {
				if (mediaController.mediaItemCount == 1) {
					mediaController.stop()
					mediaController.clearMediaItems()
					sendStoppedEvent()
					context.stopService(Intent(context, AudioPlaybackService::class.java))
				} else {
					mediaController.removeMediaItem(index)
				}
			}
			result.success(null)
		}
	}

	private fun sendStoppedEvent() {
		context.sendBroadcast(
			Intent(ACTION_STOPPED).setPackage(context.packageName),
		)
	}

	private fun withController(
		result: MethodChannel.Result,
		action: (MediaController) -> Unit,
	) {
		val activeController = controller
		if (activeController != null) {
			action(activeController)
			return
		}
		val future = controllerFuture ?: createController()
		future.addListener(
			{
				try {
					val connectedController = future.get()
					controller = connectedController
					action(connectedController)
				} catch (error: ExecutionException) {
					result.error(
						"AUDIO_SERVICE_UNAVAILABLE",
						error.cause?.message ?: error.message,
						null,
					)
				} catch (error: Exception) {
					result.error("AUDIO_SERVICE_UNAVAILABLE", error.message, null)
				}
			},
			mainExecutor,
		)
	}

	private fun createController(): ListenableFuture<MediaController> {
		val token = SessionToken(
			context,
			ComponentName(context, AudioPlaybackService::class.java),
		)
		return MediaController.Builder(context, token)
			.setListener(object : MediaController.Listener {})
			.buildAsync()
			.also { future ->
				controllerFuture = future
				future.addListener(
					{
						try {
							val connectedController = future.get()
							controller = connectedController
							connectedController.addListener(playerListener)
							emitState(connectedController)
						} catch (error: Exception) {
							eventSink?.error(
								"AUDIO_SERVICE_UNAVAILABLE",
								error.message,
								null,
							)
						}
					},
					mainExecutor,
				)
			}
	}

	private fun videoMediaItem(path: String, title: String): MediaItem {
		val file = File(path)
		val subtitleMimeTypes = mapOf(
			"srt" to androidx.media3.common.MimeTypes.APPLICATION_SUBRIP,
			"vtt" to androidx.media3.common.MimeTypes.TEXT_VTT,
			"ass" to androidx.media3.common.MimeTypes.TEXT_SSA,
		)
		val subtitles = subtitleMimeTypes.mapNotNull { (extension, mimeType) ->
			val sidecar = file.parentFile?.listFiles()?.firstOrNull {
				it.isFile &&
					it.nameWithoutExtension.equals(file.nameWithoutExtension, ignoreCase = true) &&
					it.extension.equals(extension, ignoreCase = true)
			} ?: return@mapNotNull null
			MediaItem.SubtitleConfiguration.Builder(Uri.fromFile(sidecar))
				.setId(sidecar.name)
				.setMimeType(mimeType)
				.build()
		}
		val folder = file.parentFile?.name.orEmpty()
		return MediaItem.Builder()
			.setMediaId(path)
			.setUri(Uri.fromFile(file))
			.setSubtitleConfigurations(subtitles)
			.setMediaMetadata(
				MediaMetadata.Builder()
					.setTitle(file.nameWithoutExtension.ifBlank { title })
					.setArtist(folder)
					.setAlbumArtist(folder)
					.setAlbumTitle(AudioPlaybackService.VIDEO_MEDIA_MODE)
					.build(),
			)
			.build()
	}

	private val playerListener = object : Player.Listener {
		override fun onRepeatModeChanged(repeatMode: Int) {
			controller?.let { emitState(it) }
		}

		override fun onPlaybackParametersChanged(
			playbackParameters: androidx.media3.common.PlaybackParameters,
		) {
			controller?.let { emitState(it) }
		}

		override fun onVolumeChanged(volume: Float) {
			controller?.let { emitState(it) }
		}

		override fun onIsPlayingChanged(isPlaying: Boolean) {
			controller?.let { emitState(it) }
		}

		override fun onPlaybackStateChanged(playbackState: Int) {
			controller?.let { emitState(it) }
		}

		override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
			lastError = null
			controller?.let { emitState(it) }
		}

		override fun onTimelineChanged(timeline: androidx.media3.common.Timeline, reason: Int) {
			controller?.let { emitState(it) }
		}

		override fun onPositionDiscontinuity(
			oldPosition: Player.PositionInfo,
			newPosition: Player.PositionInfo,
			reason: Int,
		) {
			val completedPath = if (
				reason == Player.DISCONTINUITY_REASON_AUTO_TRANSITION
			) {
				oldPosition.mediaItem?.localConfiguration?.uri?.path
			} else {
				null
			}
			controller?.let { emitState(it, completedPath = completedPath) }
		}

		override fun onPlayerError(error: PlaybackException) {
			lastError = "Could not play the current audio file: " +
				(error.message ?: error.errorCodeName)
			controller?.let { emitState(it) }
		}
	}

	private fun emitState(
		mediaController: MediaController,
		isStopped: Boolean = false,
		notificationTapped: Boolean = false,
		completedPath: String? = null,
	) {
		eventSink?.success(
			playbackState(mediaController, isStopped, notificationTapped, completedPath),
		)
	}

	private fun playbackState(
		mediaController: MediaController,
		isStopped: Boolean = false,
		notificationTapped: Boolean = false,
		completedPath: String? = null,
	): Map<String, Any?> {
		val mediaItem = mediaController.currentMediaItem
		val uriPath = mediaItem?.localConfiguration?.uri?.path
		val duration = mediaController.duration
		return mapOf(
			"isPlaying" to mediaController.isPlaying,
			"isLoading" to mediaController.isLoading,
			"path" to uriPath,
			"title" to mediaItem?.mediaMetadata?.title?.toString(),
			"folder" to mediaItem?.mediaMetadata?.albumArtist?.toString(),
			"positionMilliseconds" to mediaController.currentPosition,
			"durationMilliseconds" to if (duration == C.TIME_UNSET) 0L else duration,
			"isPlaybackCompleted" to (mediaController.playbackState == Player.STATE_ENDED),
			"completedPath" to completedPath,
			"queueIndex" to mediaController.currentMediaItemIndex.coerceAtLeast(0),
			"queueLength" to mediaController.mediaItemCount,
			"queuePaths" to (0 until mediaController.mediaItemCount).mapNotNull { index ->
				mediaController.getMediaItemAt(index).localConfiguration?.uri?.path
			},
			"mode" to when (mediaItem?.mediaMetadata?.albumTitle?.toString()) {
				"This audio" -> "singleTrack"
				"Playlist" -> "playlist"
				else -> "folder"
			},
			"repeatMode" to mediaController.repeatMode,
			"playbackSpeed" to mediaController.playbackParameters.speed,
			"volume" to mediaController.volume,
			"error" to lastError,
			"isStopped" to isStopped,
			"notificationTapped" to notificationTapped,
		)
	}

	private fun releaseController() {
		controller?.removeListener(playerListener)
		controllerFuture?.let { MediaController.releaseFuture(it) }
		controller = null
		controllerFuture = null
		lastError = null
	}

	companion object {
		private const val TAG = "AudioPlaybackChannel"
		const val EXTRA_OPEN_AUDIO_TAB = "open_audio_tab"
		const val EXTRA_OPEN_VIDEO_PLAYER = "open_video_player"
		const val ACTION_STOPPED = "com.example.modi_file_explorer2.AUDIO_STOPPED"
		private const val POSITION_UPDATE_INTERVAL_MS = 500L
		private const val PREVIOUS_RESTART_THRESHOLD_MS = 3000L
		private const val METHOD_CHANNEL = "modi_file_explorer2/audio_player"
		private const val EVENT_CHANNEL = "modi_file_explorer2/audio_player/events"
	}
}
