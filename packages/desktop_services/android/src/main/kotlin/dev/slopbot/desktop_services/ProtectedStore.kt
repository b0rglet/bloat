package dev.slopbot.desktop_services

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** A store operation that failed; [code] names a Dart DesktopErrorCode. */
internal class StoreFailure(val code: String, message: String) : Exception(message)

/** Where encrypted records are kept. */
internal interface RecordFile {
    fun get(name: String): String?

    /** Returns false when the change could not be written. */
    fun put(name: String, value: String): Boolean

    fun remove(name: String): Boolean
}

/**
 * Opaque application records, like the Windows and Linux stores: one unscoped
 * store per application.
 *
 * Each value is encrypted with AES-GCM under [key], with the record's name as
 * associated data, so a record cannot be moved to another name. A record that
 * fails to decrypt is reported, never deleted. Calls must be serialized.
 */
internal class ProtectedStore(
    private val records: RecordFile,
    private val key: () -> SecretKey,
) {
    fun read(name: String): String? {
        check(name)
        val stored = records.get(name) ?: return null
        val bytes = try {
            Base64.getDecoder().decode(stored)
        } catch (_: IllegalArgumentException) {
            throw corrupt()
        }
        if (bytes.size < IV_BYTES + TAG_BYTES || bytes[0] != FORMAT) throw corrupt()
        val cipher = Cipher.getInstance(TRANSFORMATION)
        try {
            cipher.init(
                Cipher.DECRYPT_MODE,
                key(),
                GCMParameterSpec(TAG_BYTES * 8, bytes, 1, IV_BYTES),
            )
            cipher.updateAAD(associatedData(name))
            val plain = cipher.doFinal(bytes, 1 + IV_BYTES, bytes.size - 1 - IV_BYTES)
            return String(plain, Charsets.UTF_8)
        } catch (_: javax.crypto.AEADBadTagException) {
            throw corrupt()
        } catch (_: java.security.GeneralSecurityException) {
            throw StoreFailure("failed", "The protected store could not decrypt a record.")
        }
    }

    fun write(name: String, value: String) {
        check(name)
        val plain = value.toByteArray(Charsets.UTF_8)
        if (plain.size > MAX_VALUE) {
            throw StoreFailure("invalidInput", "The protected value is too large.")
        }
        val sealed = try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            // Android Keystore chooses a fresh random IV for every encryption.
            cipher.init(Cipher.ENCRYPT_MODE, key())
            cipher.updateAAD(associatedData(name))
            val iv = cipher.iv
            if (iv.size != IV_BYTES) {
                throw StoreFailure("failed", "The protected store produced an unexpected IV.")
            }
            byteArrayOf(FORMAT) + iv + cipher.doFinal(plain)
        } catch (_: java.security.GeneralSecurityException) {
            throw StoreFailure("failed", "The protected store could not encrypt a record.")
        }
        if (!records.put(name, Base64.getEncoder().encodeToString(sealed))) {
            throw StoreFailure("failed", "The protected store could not be written.")
        }
    }

    fun delete(name: String) {
        check(name)
        if (!records.remove(name)) {
            throw StoreFailure("failed", "The protected store could not be written.")
        }
    }

    private fun check(name: String) {
        if (name.isEmpty() || name.length > MAX_KEY || name.startsWith(RESERVED)) {
            throw StoreFailure("invalidInput", "Invalid protected storage key.")
        }
    }

    private fun corrupt() =
        StoreFailure("failed", "A protected record is damaged or was not written by this installation.")

    private fun associatedData(name: String) = "$DOMAIN\u0000$name".toByteArray(Charsets.UTF_8)

    companion object {
        // Limits match the Windows store.
        const val MAX_KEY = 1024
        const val MAX_VALUE = 1024 * 1024
        const val RESERVED = "desktop_services."
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_BYTES = 12
        const val TAG_BYTES = 16
        const val FORMAT: Byte = 1
        const val DOMAIN = "dev.slopbot.desktop_services/protected-store/v1"
        private const val KEY_ALIAS = "dev.slopbot.desktop_services.protected-store.v1"
        private const val PREFERENCES = "dev.slopbot.desktop_services.protected-store"

        /** The store backed by app-private preferences and an Android Keystore key. */
        fun open(context: Context): ProtectedStore {
            val preferences = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            val records = object : RecordFile {
                override fun get(name: String) = preferences.getString(name, null)

                override fun put(name: String, value: String) =
                    preferences.edit().putString(name, value).commit()

                override fun remove(name: String) = preferences.edit().remove(name).commit()
            }
            var cached: SecretKey? = null
            return ProtectedStore(records) {
                cached ?: keystoreKey().also { cached = it }
            }
        }

        /** A non-exportable AES-256 key that never leaves Android Keystore. */
        private fun keystoreKey(): SecretKey {
            val keystore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            (keystore.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
            val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            generator.init(
                KeyGenParameterSpec.Builder(
                    KEY_ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            return generator.generateKey()
        }
    }
}
