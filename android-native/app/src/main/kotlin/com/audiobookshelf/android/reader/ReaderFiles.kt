package com.audiobookshelf.android.reader

import com.audiobookshelf.core.AbsJson
import com.audiobookshelf.core.AccountIdentity
import com.audiobookshelf.core.writeAtomically
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.Serializable
import java.io.File
import java.security.MessageDigest

/** Saved primary and companion documents remain discoverable after an offline process restart. */
class ReaderFiles(private val directory: File) {
    @Serializable data class Entry(val account: AccountIdentity, val itemId: String, val fileId: String,
        val supplementary: Boolean, val title: String, val format: String,
        /** How often the title's progress had been discarded when the server was last asked; needed to send pages read offline. */
        val progressGeneration: Long? = null) {
        val id get() = key(account, itemId, fileId, supplementary)
    }
    @Serializable private data class Index(val version: Int = 1, val files: List<Entry> = emptyList())
    private val index = File(directory, "index.json")
    var writable = true; private set
    private val mutable = MutableStateFlow(read())
    val entries: StateFlow<List<Entry>> = mutable
    fun file(account: AccountIdentity, itemId: String, fileId: String, supplementary: Boolean) = File(directory, key(account, itemId, fileId, supplementary) + ".bin")
    @Synchronized fun retain(entry: Entry) {
        check(writable) { "Unreadable saved document associations are preserved" }
        directory.mkdirs()
        val known = entry.progressGeneration ?: progressGeneration(entry.account, entry.itemId)
        save(mutable.value.filterNot { it.id == entry.id } + entry.copy(progressGeneration = known))
    }
    fun progressGeneration(account: AccountIdentity, itemId: String) =
        mutable.value.filter { it.account == account && it.itemId == itemId }.mapNotNull { it.progressGeneration }.maxOrNull()
    @Synchronized fun updateProgressGeneration(account: AccountIdentity, itemId: String, generation: Long) {
        val next = mutable.value.map { if (it.account == account && it.itemId == itemId) it.copy(progressGeneration = generation) else it }
        if (writable && next != mutable.value) save(next)
    }
    /** Keeps the server's [answer] unless a discard finished here since [asked] was read; returns the one that counts. */
    @Synchronized fun answeredProgressGeneration(account: AccountIdentity, itemId: String, answer: Long, asked: Long?): Long {
        val known = progressGeneration(account, itemId)
        if (known != null && known != asked) return known
        updateProgressGeneration(account, itemId, answer)
        return answer
    }
    @Synchronized fun remove(entry: Entry) {
        check(writable) { "Unreadable saved document associations are preserved" }
        save(mutable.value.filterNot { it.id == entry.id })
        file(entry.account, entry.itemId, entry.fileId, entry.supplementary).delete()
    }
    private fun save(files: List<Entry>) {
        writeAtomically(index, AbsJson.encodeToString(Index.serializer(), Index(files = files)).toByteArray())
        mutable.value = files
    }
    private fun read(): List<Entry> {
        if (!index.exists()) return emptyList()
        return runCatching { AbsJson.decodeFromString(Index.serializer(), index.readText()).also { check(it.version == 1) }.files }
            .getOrElse { writable = false; emptyList() }
    }
    companion object {
        private fun key(account: AccountIdentity, itemId: String, fileId: String, supplementary: Boolean) =
            MessageDigest.getInstance("SHA-256").digest("${account.server}\n${account.userId}\n$itemId\n$fileId\n$supplementary".toByteArray()).joinToString("") { "%02x".format(it) }
    }
}
