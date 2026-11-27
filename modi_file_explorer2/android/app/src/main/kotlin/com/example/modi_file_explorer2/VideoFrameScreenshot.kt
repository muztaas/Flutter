package com.example.modi_file_explorer2

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Matrix
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.view.PixelCopy
import android.view.Surface
import io.flutter.plugin.common.MethodChannel
import java.io.File

internal object VideoFrameScreenshot {
	fun captureAndSave(
		context: Context,
		surface: Surface,
		width: Int,
		height: Int,
		rotationDegrees: Int = 0,
		videoName: String,
		positionMilliseconds: Long,
		result: MethodChannel.Result,
	) {
		if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
			result.error("SCREENSHOT_UNSUPPORTED", "Frame capture is unavailable on this Android version", null)
			return
		}
		if (!surface.isValid || width <= 0 || height <= 0) {
			result.error("SCREENSHOT_UNAVAILABLE", "The current video frame is not ready", null)
			return
		}

		val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
		try {
			PixelCopy.request(
				surface,
				bitmap,
				{ copyResult ->
					if (copyResult != PixelCopy.SUCCESS) {
						bitmap.recycle()
						result.error(
							"SCREENSHOT_CAPTURE_FAILED",
							"Could not capture the current video frame",
							null,
						)
						return@request
					}

					val frameBitmap = try {
						if (rotationDegrees % 360 == 0) {
							bitmap
						} else {
							Bitmap.createBitmap(
								bitmap,
								0,
								0,
								width,
								height,
								Matrix().apply { postRotate(rotationDegrees.toFloat()) },
								true,
							)
						}
					} catch (error: Exception) {
						bitmap.recycle()
						result.error(
							"SCREENSHOT_CAPTURE_FAILED",
							error.message ?: "Could not orient the captured video frame",
							null,
						)
						return@request
					}

					var imageUri: Uri? = null
					try {
						val fileName =
							"${sanitizeName(videoName)}_${formatPosition(positionMilliseconds)}.png"
						val values = ContentValues().apply {
							put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
							put(MediaStore.Images.Media.MIME_TYPE, "image/png")
							if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
								put(
									MediaStore.Images.Media.RELATIVE_PATH,
									"${Environment.DIRECTORY_PICTURES}/modi_file_explorer2/Screenshots",
								)
								put(MediaStore.Images.Media.IS_PENDING, 1)
							} else {
								val directory = File(
									Environment.getExternalStoragePublicDirectory(
										Environment.DIRECTORY_PICTURES,
									),
									"modi_file_explorer2/Screenshots",
								)
								if (!directory.exists() && !directory.mkdirs()) {
									throw IllegalStateException("Could not create the Screenshots folder")
								}
								put(
									MediaStore.Images.Media.DATA,
									File(directory, fileName).absolutePath,
								)
							}
						}
						imageUri = context.contentResolver.insert(
							MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
							values,
						) ?: throw IllegalStateException("Could not create the screenshot file")
						context.contentResolver.openOutputStream(imageUri!!).use { output ->
							if (output == null || !frameBitmap.compress(Bitmap.CompressFormat.PNG, 100, output)) {
								throw IllegalStateException("Could not write the screenshot image")
							}
						}
						if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
							context.contentResolver.update(
								imageUri!!,
								ContentValues().apply {
									put(MediaStore.Images.Media.IS_PENDING, 0)
								},
								null,
								null,
							)
						}
						result.success(fileName)
					} catch (error: Exception) {
						imageUri?.let { context.contentResolver.delete(it, null, null) }
						result.error(
							"SCREENSHOT_SAVE_FAILED",
							error.message ?: "Could not save the screenshot",
							null,
						)
					} finally {
						if (frameBitmap !== bitmap) bitmap.recycle()
						frameBitmap.recycle()
					}
				},
				Handler(Looper.getMainLooper()),
			)
		} catch (error: Exception) {
			bitmap.recycle()
			result.error(
				"SCREENSHOT_CAPTURE_FAILED",
				error.message ?: "Could not capture the current video frame",
				null,
			)
		}
	}

	private fun sanitizeName(name: String): String =
		name.substringBeforeLast('.', name)
			.replace(Regex("[^A-Za-z0-9._-]+"), "_")
			.trim('_')
			.ifBlank { "video" }

	private fun formatPosition(positionMilliseconds: Long): String {
		val totalSeconds = (positionMilliseconds / 1000).coerceAtLeast(0L)
		val hours = totalSeconds / 3600
		val minutes = (totalSeconds % 3600) / 60
		val seconds = totalSeconds % 60
		return "%02d%02d%02d".format(hours, minutes, seconds)
	}
}
