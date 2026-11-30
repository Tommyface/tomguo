package com.tomguo.ti

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.os.Build
import android.os.Environment
import android.os.SystemClock
import android.provider.MediaStore
import android.util.Size
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * 本地视频索引通道：MediaStore 全量查询 + 系统缩略图 + 运行时权限。
 * 只做「发现与元数据」，播放仍由 Dart 侧 media_kit 处理绝对路径。
 */
class LocalMediaChannel(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "duanju/local_media")
    private var pendingPermission: MethodChannel.Result? = null
    private val permissionRequest = 4211

    fun attach() {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "permissions" -> result.success(permissionState())
                "requestPermission" -> requestPermission(result)
                "queryVideos" -> {
                    if (!hasAnyPermission()) {
                        result.success(emptyResult(partial = false))
                    } else {
                        result.success(runCatching { queryVideos() }.getOrElse { failure(it) })
                    }
                }
                "volumes" -> result.success(runCatching { volumePaths() }.getOrElse { emptyList<String>() })
                "thumbnail" -> {
                    val id = call.argument<Number>("id")?.toLong()
                    val size = call.argument<Number>("size")?.toInt() ?: 320
                    if (id == null) {
                        result.success(null)
                    } else {
                        result.success(runCatching { thumbnail(id, size.coerceIn(96, 1024)) }.getOrNull())
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun detach() {
        channel.setMethodCallHandler(null)
    }

    fun onPermissionResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (requestCode != permissionRequest) return
        val pending = pendingPermission ?: return
        pendingPermission = null
        pending.success(permissionState())
    }

    private fun failure(error: Throwable): Map<String, Any?> =
        emptyResult(partial = permissionState()["partial"] == true) +
            mapOf("error" to (error.message ?: error.javaClass.simpleName))

    private fun emptyResult(partial: Boolean): Map<String, Any?> = mapOf(
        "items" to emptyList<Map<String, Any?>>(),
        "partialAccess" to partial,
        "volumes" to runCatching { volumePaths() }.getOrElse { emptyList<String>() },
        "elapsedMs" to 0
    )

    private fun permissionState(): Map<String, Any> {
        val granted = hasAnyPermission()
        val partial = Build.VERSION.SDK_INT >= 34 && !hasVideoPermission() && hasSelectedPermission()
        return mapOf("granted" to granted, "partial" to partial)
    }

    private fun hasVideoPermission(): Boolean = when {
        Build.VERSION.SDK_INT >= 33 ->
            activity.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
        else ->
            activity.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
    }

    private fun hasSelectedPermission(): Boolean {
        if (Build.VERSION.SDK_INT < 34) return false
        return activity.checkSelfPermission("android.permission.READ_MEDIA_VISUAL_USER_SELECTED") ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun hasAnyPermission(): Boolean =
        hasVideoPermission() || hasSelectedPermission()

    private fun requestPermission(result: MethodChannel.Result) {
        if (hasVideoPermission()) {
            result.success(permissionState())
            return
        }
        if (pendingPermission != null) {
            result.success(permissionState())
            return
        }
        val permissions = when {
            Build.VERSION.SDK_INT >= 34 -> arrayOf(
                Manifest.permission.READ_MEDIA_VIDEO,
                "android.permission.READ_MEDIA_VISUAL_USER_SELECTED"
            )
            Build.VERSION.SDK_INT >= 33 -> arrayOf(Manifest.permission.READ_MEDIA_VIDEO)
            else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        pendingPermission = result
        activity.requestPermissions(permissions, permissionRequest)
    }

    private fun allVolumesUri() =
        if (Build.VERSION.SDK_INT >= 29) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL)
        else MediaStore.Video.Media.EXTERNAL_CONTENT_URI

    private fun queryVideos(): Map<String, Any?> {
        val started = SystemClock.elapsedRealtime()
        val projection = mutableListOf(
            MediaStore.Video.Media._ID,
            MediaStore.Video.Media.DISPLAY_NAME,
            MediaStore.Video.Media.SIZE,
            MediaStore.Video.Media.DATE_MODIFIED,
            MediaStore.Video.Media.DURATION,
            MediaStore.Video.Media.WIDTH,
            MediaStore.Video.Media.HEIGHT,
            MediaStore.Video.Media.MIME_TYPE,
            MediaStore.Video.Media.DATA,
            MediaStore.Video.Media.BUCKET_DISPLAY_NAME
        )
        if (Build.VERSION.SDK_INT >= 29) projection.add(MediaStore.Video.Media.RELATIVE_PATH)
        val items = ArrayList<Map<String, Any?>>(512)
        activity.contentResolver.query(
            allVolumesUri(),
            projection.toTypedArray(),
            null,
            null,
            MediaStore.Video.Media.DATE_MODIFIED + " DESC"
        )?.use { cursor ->
            val idIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media._ID)
            val nameIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DISPLAY_NAME)
            val sizeIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.SIZE)
            val mtimeIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DATE_MODIFIED)
            val durationIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.DURATION)
            val widthIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.WIDTH)
            val heightIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.HEIGHT)
            val mimeIndex = cursor.getColumnIndexOrThrow(MediaStore.Video.Media.MIME_TYPE)
            val dataIndex = cursor.getColumnIndex(MediaStore.Video.Media.DATA)
            val bucketIndex = cursor.getColumnIndex(MediaStore.Video.Media.BUCKET_DISPLAY_NAME)
            val relIndex = if (Build.VERSION.SDK_INT >= 29) {
                cursor.getColumnIndex(MediaStore.Video.Media.RELATIVE_PATH)
            } else -1
            while (cursor.moveToNext()) {
                val id = cursor.getLong(idIndex)
                val path = if (dataIndex >= 0 && !cursor.isNull(dataIndex)) cursor.getString(dataIndex) ?: "" else ""
                val name = cursor.getString(nameIndex) ?: ""
                if (path.isEmpty() && name.isEmpty()) continue
                val rel = if (relIndex >= 0) cursor.getString(relIndex) ?: "" else ""
                items.add(
                    mapOf(
                        "id" to id,
                        "path" to path,
                        "name" to name,
                        "bucket" to if (bucketIndex >= 0) cursor.getString(bucketIndex) ?: "" else "",
                        "relPath" to rel,
                        "bytes" to cursor.getLong(sizeIndex),
                        "durationMs" to cursor.getLong(durationIndex),
                        "width" to cursor.getInt(widthIndex),
                        "height" to cursor.getInt(heightIndex),
                        "mime" to if (mimeIndex >= 0) cursor.getString(mimeIndex) ?: "" else "",
                        "mtime" to cursor.getLong(mtimeIndex) * 1000L,
                        "volume" to volumeOf(path)
                    )
                )
            }
        }
        return mapOf(
            "items" to items,
            "partialAccess" to (Build.VERSION.SDK_INT >= 34 && !hasVideoPermission() && hasSelectedPermission()),
            "volumes" to volumePaths(),
            "elapsedMs" to (SystemClock.elapsedRealtime() - started)
        )
    }

    private fun volumeOf(path: String): String {
        if (path.isEmpty()) return ""
        val primary = Environment.getExternalStorageDirectory()?.absolutePath ?: return ""
        if (path == primary || path.startsWith("$primary/")) return "primary"
        val parts = path.split('/')
        return if (parts.size > 2 && parts[1] == "storage") parts[2] else ""
    }

    private fun volumePaths(): List<String> {
        val out = LinkedHashSet<String>()
        val primary = Environment.getExternalStorageDirectory()
        if (primary != null && primary.canRead()) out.add(primary.absolutePath)
        val storage = File("/storage")
        storage.listFiles()?.forEach { file ->
            val name = file.name
            if (!file.isDirectory || !file.canRead()) return@forEach
            if (name == "emulated" || name == "self" || name == "sdcard0") return@forEach
            if (name.startsWith(".")) return@forEach
            out.add(file.absolutePath)
        }
        return out.toList()
    }

    private fun thumbnail(id: Long, size: Int): ByteArray? {
        val bitmap: Bitmap? = runCatching {
            val uri = ContentUris.withAppendedId(allVolumesUri(), id)
            if (Build.VERSION.SDK_INT >= 29) {
                activity.contentResolver.loadThumbnail(uri, Size(size, size), null)
            } else {
                @Suppress("DEPRECATION")
                MediaStore.Video.Thumbnails.getThumbnail(
                    activity.contentResolver,
                    id,
                    MediaStore.Video.Thumbnails.MINI_KIND,
                    null
                )
            }
        }.getOrNull() ?: return null
        val stream = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.JPEG, 82, stream)
        bitmap.recycle()
        return stream.toByteArray()
    }
}
