package tech.zmns.kiteclef

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class SecretVault(context: Context) {
    private val records = context.getSharedPreferences("rd.mobile.vault.v1", Context.MODE_PRIVATE)
    private val alias = "rd.mobile.vault.key.v1"
    private val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun key(): SecretKey =
        store.getKey(alias, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }

    fun read(name: String): String? {
        val record = records.getString(name, null) ?: return null
        val blob = Base64.decode(record, Base64.NO_WRAP)
        require(blob.size >= 28)
        val aes = Cipher.getInstance("AES/GCM/NoPadding")
        aes.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, blob.copyOfRange(0, 12)))
        aes.updateAAD(name.toByteArray())
        return String(aes.doFinal(blob, 12, blob.size - 12), Charsets.UTF_8)
    }
    fun write(name: String, value: String) {
        val bytes = value.toByteArray()
        require(bytes.size <= 65536)
        val aes = Cipher.getInstance("AES/GCM/NoPadding")
        aes.init(Cipher.ENCRYPT_MODE, key())
        aes.updateAAD(name.toByteArray())
        check(aes.iv.size == 12)
        val blob = Base64.encodeToString(aes.iv + aes.doFinal(bytes), Base64.NO_WRAP)
        check(records.edit().putString(name, blob).commit())
    }
    fun delete(name: String) { check(records.edit().remove(name).commit()) }
}
