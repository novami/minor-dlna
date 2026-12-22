import Foundation

/// The media index in SQLite (WAL): one connection writes (scanner), another reads (Browse), so a scan never blocks the TV.
nonisolated final class Store: Sendable {
	let writer: Database
	let reader: Database

	static var defaultURL: URL { AppPaths.support.appending(path: "library.sqlite") }

	init(url: URL = Store.defaultURL) throws {
		try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		writer = try Database(path: url.path)
		try writer.execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL")
		try Self.migrate(writer)
		reader = try Database(path: url.path)
	}

	/// Each entry upgrades the schema by one user_version.
	static let migrations = [
		"""
		CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
		CREATE TABLE library (
			id   INTEGER PRIMARY KEY,
			uuid TEXT NOT NULL UNIQUE
		);
		CREATE TABLE dir (
			id         INTEGER PRIMARY KEY,
			library_id INTEGER NOT NULL REFERENCES library ON DELETE CASCADE,
			root       TEXT NOT NULL,
			rel        TEXT NOT NULL,
			parent_id  INTEGER REFERENCES dir ON DELETE CASCADE,
			name       TEXT NOT NULL,
			sort_name  TEXT NOT NULL,
			UNIQUE (library_id, root, rel)
		);
		CREATE INDEX dir_parent ON dir (parent_id, sort_name);
		-- Shows, artists, albums and genres are shared by all folders.
		CREATE TABLE show (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, sort_name TEXT NOT NULL);
		CREATE TABLE artist (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, sort_name TEXT NOT NULL);
		CREATE TABLE album (
			id         INTEGER PRIMARY KEY,
			artist_id  INTEGER NOT NULL REFERENCES artist ON DELETE CASCADE,
			title      TEXT NOT NULL,
			sort_title TEXT NOT NULL,
			year       INTEGER,
			UNIQUE (artist_id, title)
		);
		CREATE INDEX album_artist ON album (artist_id, sort_title);
		CREATE TABLE genre (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, sort_name TEXT NOT NULL);
		CREATE TABLE item (
			id             INTEGER PRIMARY KEY,
			library_id     INTEGER NOT NULL REFERENCES library ON DELETE CASCADE,
			dir_id         INTEGER NOT NULL REFERENCES dir ON DELETE CASCADE,
			path           TEXT NOT NULL,
			name           TEXT NOT NULL,
			mime           TEXT NOT NULL,
			size           INTEGER NOT NULL,
			mtime          INTEGER NOT NULL,
			added_at       INTEGER NOT NULL,
			title          TEXT NOT NULL,
			sort_title     TEXT NOT NULL,
			year           INTEGER,
			show_id        INTEGER REFERENCES show ON DELETE SET NULL,
			season         INTEGER,
			episode        INTEGER,
			episode_title  TEXT,
			subtitle       TEXT,
			taken_at       INTEGER,
			orientation    INTEGER,
			artist         TEXT,
			artist_id      INTEGER REFERENCES artist ON DELETE SET NULL,
			album_id       INTEGER REFERENCES album ON DELETE SET NULL,
			genre_id       INTEGER REFERENCES genre ON DELETE SET NULL,
			disc           INTEGER,
			track          INTEGER,
			has_art        INTEGER NOT NULL DEFAULT 0,
			-- technical details from the container readers; probed: 0 pending, 1 done, 2 failed (retried when the file changes)
			probed         INTEGER NOT NULL DEFAULT 0,
			duration_ms    INTEGER,
			width          INTEGER,
			height         INTEGER,
			bitrate        INTEGER,
			container      TEXT,
			video_codec    TEXT,
			audio_codec    TEXT,
			pix_fmt        TEXT,
			audio_channels INTEGER,
			category       TEXT NOT NULL,
			UNIQUE (library_id, path)
		);
		CREATE INDEX item_dir ON item (dir_id, sort_title);
		CREATE INDEX item_added ON item (category, added_at, id);
		CREATE INDEX item_show ON item (show_id, season, episode);
		CREATE INDEX item_taken ON item (category, taken_at);
		CREATE INDEX item_album ON item (album_id, disc, track);
		CREATE INDEX item_artist ON item (artist_id);
		CREATE INDEX item_genre ON item (genre_id);
		CREATE INDEX item_probe ON item (probed);
		CREATE INDEX item_category ON item (category, sort_title);
		-- A movie (file title|year) or show (name|) matched to Wikidata; status: 0 not found yet, 1 automatic, 2 by hand, 3 none by hand
		CREATE TABLE title_match (
			id         INTEGER PRIMARY KEY,
			kind       TEXT NOT NULL,
			query      TEXT NOT NULL,
			status     INTEGER NOT NULL DEFAULT 0,
			wikidata   TEXT,
			title      TEXT,
			sort_title TEXT,
			orig_title TEXT,
			year       INTEGER,
			overview   TEXT,
			genres     TEXT,
			director   TEXT,
			cast       TEXT,
			runtime    INTEGER,
			poster     INTEGER NOT NULL DEFAULT 0,
			checked_at INTEGER NOT NULL DEFAULT 0,
			UNIQUE (kind, query)
		);
		-- Watch progress keyed by file path (survives reindexing) and TVs found on the network.
		CREATE TABLE play_state (
			path        TEXT PRIMARY KEY,
			position_ms INTEGER NOT NULL DEFAULT 0,
			duration_ms INTEGER NOT NULL DEFAULT 0,
			watched     INTEGER NOT NULL DEFAULT 0,
			updated_at  INTEGER NOT NULL
		);
		CREATE TABLE renderer (
			udn      TEXT PRIMARY KEY,
			name     TEXT NOT NULL,
			maker    TEXT NOT NULL DEFAULT '',
			model    TEXT NOT NULL DEFAULT '',
			location TEXT NOT NULL,
			ip       TEXT NOT NULL,
			mac      TEXT NOT NULL DEFAULT '',
			seen_at  INTEGER NOT NULL
		);
		""",
		// Folded text of titles, so a search runs in SQL instead of loading the whole index, and triggers keep it current.
		"""
		ALTER TABLE item ADD COLUMN search TEXT NOT NULL DEFAULT '';
		ALTER TABLE show ADD COLUMN search TEXT NOT NULL DEFAULT '';
		ALTER TABLE title_match ADD COLUMN search TEXT NOT NULL DEFAULT '';
		UPDATE item SET search = fold(title || ' ' || IFNULL(episode_title, '') || ' ' || IFNULL(artist, ''));
		UPDATE show SET search = fold(name);
		UPDATE title_match SET search = fold(IFNULL(title, ''));
		CREATE TRIGGER item_search_new AFTER INSERT ON item BEGIN
			UPDATE item SET search = fold(new.title || ' ' || IFNULL(new.episode_title, '') || ' ' || IFNULL(new.artist, '')) WHERE id = new.id;
		END;
		CREATE TRIGGER item_search_set AFTER UPDATE OF title, episode_title, artist ON item BEGIN
			UPDATE item SET search = fold(new.title || ' ' || IFNULL(new.episode_title, '') || ' ' || IFNULL(new.artist, '')) WHERE id = new.id;
		END;
		CREATE TRIGGER show_search_new AFTER INSERT ON show BEGIN
			UPDATE show SET search = fold(new.name) WHERE id = new.id;
		END;
		CREATE TRIGGER show_search_set AFTER UPDATE OF name ON show BEGIN
			UPDATE show SET search = fold(new.name) WHERE id = new.id;
		END;
		CREATE TRIGGER match_search_new AFTER INSERT ON title_match BEGIN
			UPDATE title_match SET search = fold(IFNULL(new.title, '')) WHERE id = new.id;
		END;
		CREATE TRIGGER match_search_set AFTER UPDATE OF title ON title_match BEGIN
			UPDATE title_match SET search = fold(IFNULL(new.title, '')) WHERE id = new.id;
		END;
		""",
		// Stored overviews have no source: look them up again.
		"UPDATE title_match SET checked_at = 0 WHERE overview IS NOT NULL",
	]

	static func migrate(_ db: Database) throws {
		let version = try db.one("PRAGMA user_version") { $0.int(0) } ?? 0
		guard version <= migrations.count else {
			throw SQLiteError(code: 0, message: "index is from a newer version (schema \(version))")
		}
		for i in version..<migrations.count {
			try db.transaction {
				try db.execute(migrations[i])
				try db.execute("PRAGMA user_version = \(i + 1)")
			}
		}
	}

	/// ContentDirectory SystemUpdateID.
	func updateID() -> UInt32 {
		UInt32((try? reader.one("SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'update_id'") { $0.int64(0) }) ?? 0)
	}

	/// Increments SystemUpdateID (wrapping to 1) and returns it.
	@discardableResult
	func bumpUpdateID() throws -> UInt32 {
		let v = try writer.one("""
			INSERT INTO meta (key, value) VALUES ('update_id', '1')
			ON CONFLICT (key) DO UPDATE SET value = CAST(value AS INTEGER) % 4294967295 + 1
			RETURNING CAST(value AS INTEGER)
			""") { $0.int64(0) }
		return UInt32(v ?? 0)
	}

	/// Makes the library table match the settings; returns library UUID → row id.
	func syncLibraries(_ libs: [Library]) throws -> [UUID: Int64] {
		try writer.transaction {
			let rows = try writer.query("SELECT id, uuid FROM library") { ($0.int64(0), $0.text(1)) }
			var ids: [UUID: Int64] = [:]
			for (id, uuid) in rows {
				if let lib = libs.first(where: { $0.id.uuidString == uuid }) {
					ids[lib.id] = id
				} else {
					try writer.run("DELETE FROM library WHERE id = ?", id)
				}
			}
			for lib in libs where ids[lib.id] == nil {
				ids[lib.id] = try writer.one("INSERT INTO library (uuid) VALUES (?) RETURNING id", lib.id.uuidString) { $0.int64(0) }
			}
			// A removed library takes its items along; shows and albums only it had go too.
			try pruneEntities()
			return ids
		}
	}

	/// Drops shows, albums, artists and genres no item refers to any more; albums before artists, which they belong to.
	func pruneEntities() throws {
		for table in ["show", "album", "artist", "genre"] {
			try writer.run("DELETE FROM \(table) WHERE id NOT IN (SELECT \(table)_id FROM item WHERE \(table)_id IS NOT NULL)")
		}
	}
}
