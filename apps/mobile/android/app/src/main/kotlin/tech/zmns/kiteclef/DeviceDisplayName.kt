package tech.zmns.kiteclef

import android.content.ContentResolver
import android.os.Build
import android.provider.Settings

private fun genericAndroidLabel(value: String): Boolean {
    val normalized = value.filterNot { it.isWhitespace() }.lowercase()
    return normalized in setOf("", "android", "androidphone", "android手机")
}

// System display label only. Do not access Bluetooth, serial numbers, or IDs.
internal fun readAndroidDisplayName(resolver: ContentResolver): String? {
    val configured = try {
        Settings.Global.getString(resolver, Settings.Global.DEVICE_NAME)
    } catch (_: SecurityException) {
        null
    }
    return chooseAndroidDisplayName(configured, Build.MANUFACTURER, Build.MODEL)
}

internal fun chooseAndroidDisplayName(configured: String?, manufacturer: String?, model: String?): String? {
    val customName = configured.orEmpty().trim()
    if (!genericAndroidLabel(customName)) return customName
    val maker = manufacturer.orEmpty().trim().takeUnless { it.equals(Build.UNKNOWN, true) }.orEmpty()
    val product = model.orEmpty().trim().takeUnless { it.equals(Build.UNKNOWN, true) }.orEmpty()
    val label = if (maker.isNotEmpty() && product.isNotEmpty() &&
        !product.equals(maker, true) && !product.startsWith("$maker ", true)) "$maker $product"
        else product.ifEmpty { maker }
    return label.takeUnless(::genericAndroidLabel)
}
