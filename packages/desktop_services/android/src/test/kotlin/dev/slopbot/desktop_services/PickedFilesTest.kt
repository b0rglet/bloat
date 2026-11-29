package dev.slopbot.desktop_services

import java.io.ByteArrayInputStream
import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files
import kotlin.random.Random
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class PickedFilesTest {
    private val directory = Files.createTempDirectory("picked-files").toFile()
    private val files = PickedFiles()

    @AfterTest
    fun cleanUp() {
        files.close()
        directory.deleteRecursively()
    }

    private fun source(bytes: ByteArray): PickedFile {
        val file = File(directory, "source").apply { writeBytes(bytes) }
        val access = RandomAccessFile(file, "r")
        return PickedFile("source.bin", "application/octet-stream", file.length(), access.channel)
    }

    @Test
    fun readsComeFromTheRequestedOffsetUpToTheEnd() {
        val bytes = Random(1).nextBytes(PickedFiles.MAX_READ + 1000)
        val id = files.add(source(bytes))
        assertContentEquals(bytes.copyOfRange(0, PickedFiles.MAX_READ), files.read(id, 0, PickedFiles.MAX_READ))
        assertContentEquals(
            bytes.copyOfRange(PickedFiles.MAX_READ, bytes.size),
            files.read(id, PickedFiles.MAX_READ.toLong(), PickedFiles.MAX_READ),
        )
        assertEquals(0, files.read(id, bytes.size.toLong(), 10).size)
    }

    @Test
    fun invalidReadsAndClosedSelectionsFail() {
        val id = files.add(source(byteArrayOf(1, 2, 3)))
        for ((offset, length) in listOf(-1L to 1, 0L to 0, 0L to PickedFiles.MAX_READ + 1)) {
            assertEquals("failed", assertFailsWith<FileFailure> { files.read(id, offset, length) }.code)
        }
        assertFailsWith<FileFailure> { files.read("unknown", 0, 1) }
        files.close(id)
        files.close(id)
        assertFailsWith<FileFailure> { files.read(id, 0, 1) }
    }

    @Test
    fun snapshotsAreReadableAndDeletedOnClose() {
        val bytes = Random(2).nextBytes(5000)
        val snapshot = PickedFile.snapshot("pipe.jpg", "image/jpeg", ByteArrayInputStream(bytes), directory)
        assertEquals(5000, snapshot.size)
        val copies = directory.listFiles()!!.toList()
        assertEquals(1, copies.size)
        val id = files.add(snapshot)
        assertContentEquals(bytes, files.read(id, 0, PickedFiles.MAX_READ))
        files.close(id)
        assertFalse(copies.single().exists())
    }

    @Test
    fun longStreamsStopAtTheLimitWithoutLeavingACopy() {
        val bytes = Random(3).nextBytes(5000)
        val exact = PickedFile.snapshot("pipe.bin", "application/octet-stream", ByteArrayInputStream(bytes), directory, 5000)
        assertEquals(5000, exact.size)
        exact.close()
        val error = assertFailsWith<FileFailure> {
            PickedFile.snapshot("pipe.bin", "application/octet-stream", ByteArrayInputStream(bytes), directory, 4999)
        }
        assertEquals("invalidInput", error.code)
        assertEquals("The selected file is too large.", error.message)
        assertTrue(directory.listFiles()!!.isEmpty())
    }

    @Test
    fun aCopyMustLeaveTheReserveFree() {
        val error = assertFailsWith<FileFailure> {
            PickedFile.snapshot(
                "pipe.bin",
                "application/octet-stream",
                ByteArrayInputStream(ByteArray(10)),
                directory,
                reserve = directory.usableSpace + (1L shl 30),
            )
        }
        assertEquals("invalidInput", error.code)
        assertEquals("There is not enough free space to open the selected file.", error.message)
        assertTrue(directory.listFiles()!!.isEmpty())
    }

    @Test
    fun emptyStreamsAreRejectedWithoutLeavingACopy() {
        val error = assertFailsWith<FileFailure> {
            PickedFile.snapshot("empty", "text/plain", ByteArrayInputStream(ByteArray(0)), directory)
        }
        assertEquals("failed", error.code)
        assertTrue(directory.listFiles()!!.isEmpty())
    }

    @Test
    fun closingAllReleasesEverySelection() {
        var released = 0
        repeat(3) {
            val file = File(directory, "f$it").apply { writeBytes(byteArrayOf(1)) }
            files.add(PickedFile("f", "x/y", 1, RandomAccessFile(file, "r").channel) { released++ })
        }
        files.close()
        assertEquals(3, released)
    }

    @Test
    fun namesLoseDirectoriesAndGainAnExtensionOnlyWhenMissing() {
        assertEquals("photo.jpg", selectedName("photo.jpg", "png"))
        assertEquals("photo.jpg", selectedName("photo", "jpg"))
        assertEquals("photo", selectedName("photo", null))
        assertEquals("report.pdf", selectedName("../../report.pdf", "pdf"))
        assertEquals("attachment.bin", selectedName(null, "bin"))
        assertEquals("attachment", selectedName("  ", null))
        assertEquals(".profile.txt", selectedName(".profile", "txt"))
        assertEquals("trailing..txt", selectedName("trailing.", "txt"))
    }
}
