package com.samir.flutter_background_location

import android.content.Context
import android.os.FileObserver
import android.system.Os
import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.CopyOnWriteArraySet

/** What a folder tells about the names of a database, in the order it happened. */
internal enum class NameChange { DATABASE_GONE, LOG_GONE, LOG_MADE }

/**
 * Keeps the route database between two checks ([RouteDatabaseCheck]).
 *
 * The code that opens the database uses Android's default handler, which
 * answers the first damaged page a read comes across by deleting the whole
 * file. A file that is still open stays on the disk until it is closed. So the
 * plugin keeps the database open for as long as the app runs, and when its
 * name is gone it writes what it still holds out as the damaged copy
 * ([JournalRecovery]), from which Dart reads every readable route into the new
 * database.
 *
 * The log is kept open as well. SQLite does not fold it into a database whose
 * name is gone when the connections close, and it holds everything since the
 * last checkpoint: all of a small database. SQLite makes a new log whenever
 * the database is opened again or the log is emptied, and an old one applied
 * to the file would put old pages over new ones. So the folder is watched,
 * and the log kept is always the one of that name; from the moment the
 * database's name goes it stays as it is.
 *
 * A database that is deleted while the app uses it is written out whatever a
 * check finds: a read comes across damage that no check looks for. The app
 * uses it from the moment the file is placed for the opening ([hold]) until
 * it says that it closes it ([closed]). The log does not tell: after a read
 * outside a transaction Android's handler closes the database before it
 * deletes it, and SQLite removes the log then, as it does when the app closes
 * the database itself. A database the app had closed, without a log, is
 * written out only when SQLite finds damage in it: what the app deleted
 * itself stays deleted.
 *
 * The files are only read here. The database is closed only when SQLite has
 * closed it: closing any descriptor of a file drops the locks SQLite holds on
 * it against other processes.
 *
 * The package has one connection to its database. What another connection
 * goes on writing into a deleted file after the copy was made is not kept.
 */
internal class RouteDatabaseGuard(
    private val isDamaged: (File) -> Boolean = ::findsDamage,
    private val settle: (File) -> Unit = { RouteDatabaseLocation.settle(it) },
    private val open: (File) -> FileInputStream = ::FileInputStream,
    private val isDeleted: (FileInputStream) -> Boolean = ::hasNoName,
    private val isStill: (FileInputStream, File) -> Boolean = ::isNamed,
    /** Tells every change on its own thread, in order; null when it cannot. */
    private val watch: (File, (NameChange) -> Unit) -> Closeable? = ::watchNames,
    // Copying a large file takes a while, and the watcher's thread reports
    // for every folder of the app.
    private val inBackground: (() -> Unit) -> Unit = { Thread(it, "fbl-route-rescue").start() },
    /** Remembers across a restart whether the database of that name was deleted and not kept. */
    private val rememberLost: (File, Boolean) -> Unit = { _, _ -> },
    private val sleep: (Long) -> Unit = Thread::sleep,
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    private class Held(val file: File, val stream: FileInputStream) {
        var watcher: Closeable? = null

        /** The log of that name, until [went]. */
        var log: FileInputStream? = null

        /** The folder told that the database's name is gone. */
        var went = false

        /** Who is opening the database or has it open. */
        val users = mutableSetOf<Any>()
    }

    // One lock with [RouteDatabaseLocation], which moves the files held here.
    private val lock get() = RouteDatabaseLocation.lock

    // For the log and [Held.went] alone, and never while a file is copied:
    // the watcher's thread waits for it.
    private val names = Any()
    private var held: Held? = null
    private val listeners = CopyOnWriteArraySet<() -> Unit>()

    /** [listener] hears, on any thread, that the database the app has open was deleted. */
    fun addListener(listener: () -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: () -> Unit) {
        listeners.remove(listener)
    }

    /**
     * Keeps [database], which [user] opens next or has open. [opened]: the
     * app has it open, and so heard what happened to the one before.
     */
    fun hold(database: File, user: Any = anyone, opened: Boolean = true): Unit = synchronized(lock) {
        val current = held
        if (current != null) {
            val deleted = isDeleted(current.stream)
            if (!deleted && current.file == database && isStill(current.stream, database)) {
                synchronized(names) { if (!current.went) holdLog(current) }
                current.users += user
                if (opened) rememberLost(database, false)
                return
            }
            // Deleted since, and nobody asked: what is left of it goes first.
            if (deleted) write(current, current.file)
            release()
        }
        if (!database.isFile || database.length() == 0L) return
        val kept = try {
            Held(database, open(database))
        } catch (_: IOException) {
            return
        }
        kept.users += user
        held = kept
        // Watched first, so that no change of the log is missed.
        kept.watcher = watch(database) { changed(kept, it) }
        synchronized(names) { holdLog(kept) }
        // The app has it open again and heard what happened to the last one.
        if (opened) rememberLost(database, false)
    }

    /**
     * [user] closes the database, [database] when given: what is deleted
     * once everybody closed it, the app deleted itself.
     */
    fun closed(user: Any = anyone, database: File? = null): Unit = synchronized(lock) {
        val current = held ?: return
        if (database != null && current.file != database) return
        // Deleted while it was in use, and it stays that until it is written
        // out: the app closes what is left of it before the folder tells.
        if (isDeleted(current.stream)) return
        current.users -= user
    }

    private fun changed(current: Held, change: NameChange) {
        val went = synchronized(names) {
            // The log stays the one the database had when it went.
            if (current.went) return
            when (change) {
                NameChange.LOG_GONE -> if (current.log?.let(isDeleted) == true) dropLog(current)
                NameChange.LOG_MADE -> holdLog(current)
                // The name can also be that of a file from before.
                NameChange.DATABASE_GONE -> current.went = isDeleted(current.stream)
            }
            current.went
        }
        if (went) inBackground { gone(current) }
    }

    private fun holdLog(current: Held) {
        // Without the folder's word an old log could pass for the last one,
        // and one made after the database went belongs to another database.
        if (current.watcher == null || isDeleted(current.stream)) return
        val named = logOf(current.file)
        val log = current.log
        if (log != null && isStill(log, named)) return
        dropLog(current)
        current.log = try {
            if (named.isFile) open(named) else null
        } catch (_: IOException) {
            null
        }
    }

    private fun dropLog(current: Held) {
        runCatching { current.log?.close() }
        current.log = null
    }

    /** The log the database still had when its name went; none when it was closed before. */
    private fun lastLog(current: Held): FileInputStream? {
        // The folder tells in order: what it told about the log before it
        // told that the database went is all there was.
        var waitedMs = 0L
        while (current.watcher != null && waitedMs < TOLD_MS && !synchronized(names) { current.went }) {
            sleep(TOLD_STEP_MS)
            waitedMs += TOLD_STEP_MS
        }
        return synchronized(names) {
            // Never told: nobody knows whether this log is the last one.
            if (!current.went) dropLog(current)
            current.went = true
            current.log
        }
    }

    /**
     * Writes out what Android deleted of [database]. True when it lies beside
     * [replacement] as its damaged copy now.
     */
    fun rescue(database: File, replacement: File = database): Boolean = synchronized(lock) {
        val current = held ?: return false
        if (current.file != database || !isDeleted(current.stream)) return false
        val kept = write(current, replacement)
        // Not written, as on a full phone: it stays open for the next try.
        if (kept != null) release()
        kept == true
    }

    /** Lets go of the file, as before it is moved or set aside on purpose. */
    fun release(): Unit = synchronized(lock) {
        val current = held ?: return
        held = null
        runCatching { current.watcher?.close() }
        runCatching { current.stream.close() }
        synchronized(names) {
            current.went = true
            dropLog(current)
        }
    }

    /** The folder told that the name of the database kept as [current] is gone. */
    private fun gone(current: Held) {
        val waiting = synchronized(lock) {
            // Said first: should the app end now, its next start reports it.
            (held === current).also { if (it) rememberLost(current.file, true) }
        }
        // The app noticed by itself and has it written out already.
        if (!waiting) return
        // At once: the open file is gone when the app ends. The statement
        // that came across the damage was the last one of the app's
        // connection, and what it had not committed counts for nothing.
        rescue(current.file)
        listeners.forEach { runCatching { it() } }
    }

    /** True: kept as the damaged copy. False: nothing wrong with it. Null: could not be written. */
    private fun write(current: Held, replacement: File): Boolean? {
        val damaged = JournalRecovery.damagedFile(replacement)
        val log = lastLog(current)
        // In use, or open somewhere when its name went: kept whatever a check finds.
        val wanted = log != null || current.users.isNotEmpty()
        val copy = File("${damaged.absolutePath}${if (wanted) COPYING else CHECKING}")
        return try {
            deleteWithLog(copy)
            write(current.stream, copy)
            // Under the name SQLite looks for beside the copy.
            log?.let { write(it, logOf(copy)) }
            if (!wanted && !isDamaged(copy)) {
                // Closed by the app and nothing wrong with it: the app deleted this one itself.
                deleteWithLog(copy)
                rememberLost(current.file, false)
                return false
            }
            place(copy, setOf(current.file, replacement), replacement)
            rememberLost(current.file, false)
            true
        } catch (_: Exception) {
            deleteWithLog(copy)
            rememberLost(current.file, true)
            null
        }
    }

    /** Gives [copy] its name as the damaged copy beside [replacement]; throws when it cannot. */
    private fun place(copy: File, places: Set<File>, replacement: File) {
        val damaged = JournalRecovery.damagedFile(replacement)
        val hasLog = logOf(copy).isFile
        for (place in places) JournalRecovery.keepOlder(place, replacement)
        // Before the copy has its name: Dart has still to read it.
        val unread = JournalRecovery.unreadMark(damaged)
        runCatching { unread.createNewFile() }
        // The log first: a copy without it would pass for all there was.
        if (hasLog && !logOf(copy).renameTo(logOf(damaged))) {
            unread.delete()
            throw IOException("log not renamed")
        }
        if (!copy.renameTo(damaged)) {
            if (hasLog) logOf(damaged).delete()
            unread.delete()
            throw IOException("not renamed")
        }
        // The check opened it, which can leave files behind.
        deleteWithLog(copy)
        damaged.setLastModified(nowMs())
        // Dart reads the copy without a log; this folds it in, unless
        // SQLite cannot read the file at all.
        runCatching { settle(damaged) }
    }

    /**
     * An app that ended while it wrote out what Android had deleted of
     * [database] left the pages it got to. They are all there is of that
     * database, so they become the damaged copy beside [replacement]. True
     * when they did.
     */
    fun adopt(database: File, replacement: File = database): Boolean = synchronized(lock) {
        // Still open here: the next try writes all of it.
        if (held?.let { it.file == database && isDeleted(it.stream) } == true) return false
        val unfinished = JournalRecovery.damagedFile(database).absolutePath
        // Nobody knows any more whether the app deleted that one itself.
        deleteWithLog(File("$unfinished$CHECKING"))
        val copy = File("$unfinished$COPYING")
        if (!copy.isFile || copy.length() == 0L) {
            deleteWithLog(copy)
            return false
        }
        try {
            place(copy, setOf(database, replacement), replacement)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun write(stream: FileInputStream, to: File) {
        val source = stream.channel
        FileOutputStream(to).use { out ->
            val size = source.size()
            var position = 0L
            while (position < size) {
                val moved = source.transferTo(position, size - position, out.channel)
                if (moved <= 0L) throw IOException("short copy")
                position += moved
            }
            out.fd.sync()
        }
    }

    private fun logOf(database: File) = File("${database.absolutePath}-wal")

    private fun deleteWithLog(file: File) {
        for (suffix in listOf("") + logs) File("${file.absolutePath}$suffix").delete()
    }

    companion object {
        /** Longest wait for the folder to tell what the file system already shows. */
        const val TOLD_MS = 500L
        private const val TOLD_STEP_MS = 10L

        /** What is being written of a database that is kept in any case. */
        private const val COPYING = ".copying"

        /** What is being written of one that is kept only when it is damaged. */
        private const val CHECKING = ".checking"
        private val logs = listOf("-wal", "-shm", "-journal")

        /** Whoever uses the database, where one process has one user. */
        private val anyone = Any()

        private const val PREFERENCES_NAME = "flutter_background_location_route_database"
        private const val LOST = "deleted_and_lost:"

        @Volatile
        private var shared: RouteDatabaseGuard? = null

        /** One for the process: every engine opens the same database. */
        fun of(context: Context): RouteDatabaseGuard = shared ?: synchronized(this) {
            shared ?: RouteDatabaseGuard(
                rememberLost = { file, lost ->
                    val stored = preferences(context)
                    // Asked at every opening, and nearly never anything to forget.
                    if (lost || stored.contains(LOST + file.name)) {
                        stored.edit().apply {
                            if (lost) putBoolean(LOST + file.name, true) else remove(LOST + file.name)
                        }.commit()
                    }
                },
            ).also { shared = it }
        }

        /** Whether Android deleted the database called like [database] and nothing could be kept. */
        fun lost(context: Context, database: File): Boolean =
            preferences(context).getBoolean(LOST + database.name, false)

        private fun preferences(context: Context) = context.applicationContext
            .getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)

        /** Unreadable, damaged somewhere, or impossible to tell: all are kept. */
        private fun findsDamage(copy: File): Boolean =
            RouteDatabaseLocation.isUnreadable(copy) || RouteDatabaseCheck.quickCheck(copy) != true

        private fun hasNoName(stream: FileInputStream): Boolean = try {
            Os.fstat(stream.fd).st_nlink == 0L
        } catch (_: Exception) {
            false
        }

        private fun isNamed(stream: FileInputStream, file: File): Boolean = try {
            val held = Os.fstat(stream.fd)
            val named = Os.stat(file.absolutePath)
            held.st_ino == named.st_ino && held.st_dev == named.st_dev
        } catch (_: Exception) {
            false
        }

        private fun watchNames(database: File, tell: (NameChange) -> Unit): Closeable? {
            val folder = database.parentFile ?: return null
            val name = database.name
            val log = "$name-wal"
            @Suppress("DEPRECATION")
            val observer = object : FileObserver(folder.absolutePath, DELETE or CREATE) {
                override fun onEvent(event: Int, path: String?) {
                    val deleted = event and DELETE != 0
                    when {
                        path == name && deleted -> tell(NameChange.DATABASE_GONE)
                        path == log && deleted -> tell(NameChange.LOG_GONE)
                        path == log && event and CREATE != 0 -> tell(NameChange.LOG_MADE)
                    }
                }
            }
            observer.startWatching()
            return Closeable { observer.stopWatching() }
        }
    }
}
