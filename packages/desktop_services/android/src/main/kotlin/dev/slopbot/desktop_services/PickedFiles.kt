package dev.slopbot.desktop_services

import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.util.UUID

internal class FileFailure(val code: String, override val message: String) : Exception(message)

/**
 * A selected file held open until Dart closes it, as on iOS. Providers may
 * revoke the URI grant or remove a temporary copy once the picker returns, so
 * the descriptor is opened at selection time and reads use positions on it.
 */
internal class PickedFile(
    val name: String,
    val mime: String,
    val size: Long,
    private val channel: FileChannel,
    private val release: () -> Unit = {},
) : Closeable {
    fun read(offset: Long, length: Int): ByteArray {
        val buffer = ByteBuffer.allocate(length)
        var position = offset
        while (buffer.hasRemaining()) {
            val count = channel.read(buffer, position)
            if (count <= 0) break
            position += count
        }
        return buffer.array().copyOf(buffer.position())
    }

    override fun close() {
        try {
            channel.close()
        } finally {
            release()
        }
    }

    companion object {
        /** The most of a stream that is copied, as much as Bloat saves of an attachment. */
        const val MAX_SNAPSHOT_BYTES = 4L * 1024 * 1024 * 1024

        /** The free space a copy must leave on the device. */
        const val SNAPSHOT_RESERVE = 512L * 1024 * 1024

        /**
         * Copies a stream that cannot seek, such as a provider's pipe, into a
         * private file that is deleted when the selection closes. Its size is
         * unknown until it ends, so the copy stops at [maxBytes], or earlier
         * where it would leave less than [reserve] free.
         */
        fun snapshot(
            name: String,
            mime: String,
            input: InputStream,
            directory: File,
            maxBytes: Long = MAX_SNAPSHOT_BYTES,
            reserve: Long = SNAPSHOT_RESERVE,
        ): PickedFile {
            directory.mkdirs()
            val space = directory.usableSpace - reserve
            val failure = if (space < maxBytes) {
                FileFailure("invalidInput", "There is not enough free space to open the selected file.")
            } else {
                FileFailure("invalidInput", "The selected file is too large.")
            }
            val limit = minOf(maxBytes, space)
            val file = File.createTempFile("selected-", ".part", directory)
            try {
                file.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var copied = 0L
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        copied += count
                        if (copied > limit) throw failure
                        output.write(buffer, 0, count)
                    }
                }
                val access = RandomAccessFile(file, "r")
                val size = access.length()
                if (size <= 0) {
                    access.close()
                    throw FileFailure("failed", "Could not open the selected file.")
                }
                return PickedFile(name, mime, size, access.channel) { file.delete() }
            } catch (error: Throwable) {
                file.delete()
                throw error
            }
        }
    }
}

/** Open selections by identifier. Use from one thread. */
internal class PickedFiles : Closeable {
    private val open = mutableMapOf<String, PickedFile>()

    fun add(file: PickedFile): String {
        val id = UUID.randomUUID().toString()
        open[id] = file
        return id
    }

    fun read(id: String, offset: Long, length: Int): ByteArray {
        val file = open[id]
        if (file == null || offset < 0 || length !in 1..MAX_READ) {
            throw FileFailure("failed", "Could not read the selected file.")
        }
        return try {
            file.read(offset, length)
        } catch (_: IOException) {
            throw FileFailure("failed", "Could not read the selected file.")
        }
    }

    fun close(id: String) {
        open.remove(id)?.closeQuietly()
    }

    override fun close() {
        open.values.forEach { it.closeQuietly() }
        open.clear()
    }

    private fun PickedFile.closeQuietly() {
        try {
            close()
        } catch (_: IOException) {
        }
    }

    companion object {
        const val MAX_COUNT = 4
        const val MAX_READ = 256 * 1024
    }
}

/** A provider's display name reduced to a file name, with an extension when the type gives one. */
internal fun selectedName(display: String?, extension: String?): String {
    val name = display?.substringAfterLast('/')?.trim().orEmpty().ifEmpty { "attachment" }
    val dot = name.lastIndexOf('.')
    val hasExtension = dot > 0 && dot < name.length - 1
    return if (hasExtension || extension.isNullOrEmpty()) name else "$name.$extension"
}
