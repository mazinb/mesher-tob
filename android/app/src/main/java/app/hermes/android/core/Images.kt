package app.hermes.android.core

import android.graphics.Bitmap
import android.graphics.BitmapFactory

/** Read dimensions first so compressed images cannot demand a full-size allocation. */
internal fun decodeSampled(bytes: ByteArray, limit: Int): Bitmap? {
    require(limit > 0)
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    val edge = maxOf(options.outWidth, options.outHeight)
    if (options.outWidth <= 0 || options.outHeight <= 0 || edge > 100_000) return null
    var sample = 1
    while (edge > limit.toLong() * sample) sample *= 2
    options.inJustDecodeBounds = false
    options.inSampleSize = sample
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}
