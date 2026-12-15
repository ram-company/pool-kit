internal import GRDB

extension PhotoStore {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE photo (
                    rowid INTEGER PRIMARY KEY,
                    localIdentifier TEXT NOT NULL UNIQUE,
                    source TEXT NOT NULL,
                    contentSignature TEXT NOT NULL,
                    creationDate REAL,
                    modificationDate REAL,
                    latitude REAL,
                    longitude REAL,
                    kind TEXT NOT NULL,
                    isScreenshot INTEGER NOT NULL,
                    isFavorite INTEGER NOT NULL,
                    pixelWidth INTEGER NOT NULL,
                    pixelHeight INTEGER NOT NULL,
                    duration REAL NOT NULL,
                    embedFailure TEXT
                );
                CREATE INDEX photo_creationDate ON photo(creationDate);
                CREATE INDEX photo_source ON photo(source);
                CREATE TABLE source (id TEXT PRIMARY KEY, addedAt REAL NOT NULL);
                CREATE VIRTUAL TABLE photo_location USING rtree(id, minLatitude, maxLatitude, minLongitude, maxLongitude);
                CREATE TABLE embedding (
                    photoID INTEGER PRIMARY KEY REFERENCES photo(rowid) ON DELETE CASCADE,
                    signature TEXT NOT NULL,
                    vector BLOB NOT NULL
                );
                CREATE TRIGGER photo_location_delete AFTER DELETE ON photo BEGIN
                    DELETE FROM photo_location WHERE id = old.rowid;
                END;
                """)
        }
        migrator.registerMigration("v2 video frames") { db in
            try db.execute(sql: """
                ALTER TABLE photo ADD COLUMN framesIndexed INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE video_frame (
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    signature TEXT NOT NULL,
                    time REAL NOT NULL,
                    vector BLOB NOT NULL,
                    PRIMARY KEY (photoID, signature, time)
                );
                """)
        }
        migrator.registerMigration("v3 photo traits") { db in
            try db.execute(sql: """
                ALTER TABLE photo ADD COLUMN traits INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE photo ADD COLUMN origin TEXT;
                ALTER TABLE photo ADD COLUMN sourceApp TEXT;
                ALTER TABLE photo ADD COLUMN sourceAppChecked INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE photo ADD COLUMN contentType TEXT;
                ALTER TABLE photo ADD COLUMN caption TEXT;
                ALTER TABLE photo ADD COLUMN keywords TEXT;
                ALTER TABLE photo ADD COLUMN rating INTEGER;
                ALTER TABLE photo ADD COLUMN addedDate REAL;
                ALTER TABLE photo ADD COLUMN metaSignature TEXT;
                CREATE INDEX photo_origin ON photo(origin);
                """)
        }
        migrator.registerMigration("v4 creator") { db in
            try db.execute(sql: """
                ALTER TABLE photo ADD COLUMN creatorBundleID TEXT;
                ALTER TABLE photo ADD COLUMN originExact TEXT;
                ALTER TABLE photo ADD COLUMN creatorChecked INTEGER NOT NULL DEFAULT 0;
                """)
        }
        // Origin and source app were guesses (file type, size, file name); only what Photos records stays.
        migrator.registerMigration("v4 drop inferred origin") { db in
            try db.execute(sql: """
                DROP INDEX photo_origin;
                ALTER TABLE photo DROP COLUMN origin;
                ALTER TABLE photo DROP COLUMN sourceApp;
                ALTER TABLE photo DROP COLUMN sourceAppChecked;
                """)
        }
        migrator.registerMigration("v5 creator only") { db in
            try db.execute(sql: "ALTER TABLE photo DROP COLUMN originExact")
        }
        migrator.registerMigration("v6 albums") { db in
            try db.execute(sql: """
                CREATE TABLE album (
                    rowid INTEGER PRIMARY KEY,
                    source TEXT NOT NULL,
                    id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    UNIQUE (source, id)
                );
                CREATE TABLE album_photo (
                    albumID INTEGER NOT NULL REFERENCES album(rowid) ON DELETE CASCADE,
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    PRIMARY KEY (albumID, photoID)
                ) WITHOUT ROWID;
                CREATE INDEX album_photo_photo ON album_photo(photoID);
                CREATE INDEX album_title ON album(title COLLATE NOCASE);
                """)
        }
        migrator.registerMigration("v7 events") { db in
            try db.execute(sql: """
                ALTER TABLE photo ADD COLUMN eventID INTEGER;
                CREATE INDEX photo_event ON photo(eventID);
                """)
        }
        migrator.registerMigration("v8 places") { db in
            try db.execute(sql: """
                ALTER TABLE photo ADD COLUMN placeID INTEGER;
                ALTER TABLE photo ADD COLUMN placeName TEXT;
                CREATE INDEX photo_place ON photo(placeID);
                CREATE TABLE place (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    region TEXT,
                    country TEXT,
                    countryCode TEXT NOT NULL,
                    population INTEGER NOT NULL,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL
                );
                CREATE TABLE place_name (
                    key TEXT NOT NULL,
                    placeID INTEGER NOT NULL REFERENCES place(id) ON DELETE CASCADE,
                    PRIMARY KEY (key, placeID)
                ) WITHOUT ROWID;
                """)
        }
        migrator.registerMigration("v9 text") { db in
            try db.execute(sql: """
                ALTER TABLE photo ADD COLUMN textRead INTEGER NOT NULL DEFAULT 0;
                CREATE VIRTUAL TABLE photo_text USING fts5(text, tokenize = 'unicode61 remove_diacritics 2');
                CREATE TRIGGER photo_text_delete AFTER DELETE ON photo BEGIN
                    DELETE FROM photo_text WHERE rowid = old.rowid;
                END;
                """)
        }
        migrator.registerMigration("v10 one vector per model") { db in
            try db.execute(sql: """
                CREATE TABLE embedding_new (
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    signature TEXT NOT NULL,
                    vector BLOB NOT NULL,
                    PRIMARY KEY (photoID, signature)
                );
                INSERT INTO embedding_new SELECT photoID, signature, vector FROM embedding;
                DROP TABLE embedding;
                ALTER TABLE embedding_new RENAME TO embedding;
                """)
        }
        migrator.registerMigration("v11 categories") { db in
            try db.execute(sql: """
                CREATE TABLE photo_category (
                    photoID INTEGER PRIMARY KEY REFERENCES photo(rowid) ON DELETE CASCADE,
                    version TEXT NOT NULL,
                    category TEXT NOT NULL,
                    inPool INTEGER NOT NULL,
                    confidence REAL NOT NULL,
                    margin REAL NOT NULL,
                    zeroShotCategory TEXT
                );
                CREATE INDEX photo_category_pool ON photo_category(category) WHERE inPool;
                """)
        }
        migrator.registerMigration("v12 descriptions") { db in
            try db.execute(sql: """
                CREATE TABLE photo_description (
                    rowid INTEGER PRIMARY KEY,
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    describer TEXT NOT NULL,
                    text TEXT NOT NULL,
                    UNIQUE (photoID, describer)
                );
                CREATE VIRTUAL TABLE photo_description_fts USING fts5(
                    text, content = 'photo_description', content_rowid = 'rowid', tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER photo_description_insert AFTER INSERT ON photo_description BEGIN
                    INSERT INTO photo_description_fts (rowid, text) VALUES (new.rowid, new.text);
                END;
                CREATE TRIGGER photo_description_delete AFTER DELETE ON photo_description BEGIN
                    INSERT INTO photo_description_fts (photo_description_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
                END;
                """)
        }
        migrator.registerMigration("v13 failures per model") { db in
            // A failure belongs to the model that failed, as a vector does. The empty signature is a
            // photo no model can have: neither the Mac nor iCloud has its pixels.
            try db.execute(sql: """
                CREATE TABLE embedding_failure (
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    signature TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    PRIMARY KEY (photoID, signature)
                ) WITHOUT ROWID;
                INSERT INTO embedding_failure (photoID, signature, reason)
                    SELECT rowid, '', embedFailure FROM photo WHERE embedFailure IS NOT NULL;
                UPDATE photo SET embedFailure = NULL WHERE embedFailure IS NOT NULL;
                CREATE INDEX embedding_signature ON embedding(signature);
                """)
        }
        migrator.registerMigration("v14 details read") { db in
            // Set once a listing that can read captions, keywords and ratings has listed the photo:
            // only then may a sync reuse the stored ones instead of reading them again.
            try db.execute(sql: "ALTER TABLE photo ADD COLUMN detailsRead INTEGER NOT NULL DEFAULT 0")
        }
        migrator.registerMigration("v15 faces") { db in
            // Faces, their vectors and their groups are all made from the photos and can be made
            // again. What the person said about them (names, merges) is kept outside the index.
            try db.execute(sql: """
                CREATE TABLE face (
                    rowid INTEGER PRIMARY KEY,
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    x REAL NOT NULL,
                    y REAL NOT NULL,
                    width REAL NOT NULL,
                    height REAL NOT NULL,
                    pixels INTEGER NOT NULL,
                    quality REAL,
                    roll REAL,
                    yaw REAL,
                    pitch REAL,
                    sharpness REAL,
                    eyeOpenness REAL
                );
                CREATE INDEX face_photo ON face(photoID);
                CREATE TABLE face_vector (
                    faceID INTEGER NOT NULL REFERENCES face(rowid) ON DELETE CASCADE,
                    source TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    confidence REAL,
                    vector BLOB NOT NULL,
                    PRIMARY KEY (faceID, source)
                ) WITHOUT ROWID;
                CREATE INDEX face_vector_source ON face_vector(source, revision);
                CREATE TABLE face_pass (
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    source TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    PRIMARY KEY (photoID, source)
                ) WITHOUT ROWID;
                CREATE TABLE face_group (
                    faceID INTEGER PRIMARY KEY REFERENCES face(rowid) ON DELETE CASCADE,
                    groupID INTEGER NOT NULL
                );
                CREATE INDEX face_group_group ON face_group(groupID);
                CREATE TABLE named_face (
                    photoID INTEGER NOT NULL REFERENCES photo(rowid) ON DELETE CASCADE,
                    person TEXT NOT NULL,
                    name TEXT NOT NULL,
                    isOwner INTEGER NOT NULL,
                    x REAL NOT NULL,
                    y REAL NOT NULL
                );
                CREATE INDEX named_face_photo ON named_face(photoID);
                CREATE TABLE people_state (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                """)
        }
        migrator.registerMigration("v16 source positions") { db in
            try db.execute(sql: "CREATE TABLE source_position (source TEXT PRIMARY KEY, position BLOB NOT NULL) WITHOUT ROWID")
        }
        registerWatches(in: &migrator)
        // Where a first listing that hands its photos over as it reads them has got to; gone once a whole listing is saved.
        migrator.registerMigration("v20 listing reach") { db in
            try db.execute(sql: "CREATE TABLE listing_reach (source TEXT PRIMARY KEY, after REAL, expected INTEGER) WITHOUT ROWID")
        }
        // What a search needs to trust the vectors it keeps in a file beside the index, all kept by triggers so no
        // write can forget: `mark` changes with every change to a stored vector, `removed` counts those that left,
        // and a vector's token names one write of it.
        migrator.registerMigration("v21 vector marks") { db in
            try db.execute(sql: """
                CREATE TABLE vector_mark (id INTEGER PRIMARY KEY CHECK (id = 0), mark INTEGER NOT NULL, removed INTEGER NOT NULL);
                INSERT INTO vector_mark VALUES (0, random(), 0);
                CREATE TABLE vector_token (
                    signature TEXT NOT NULL,
                    photoID INTEGER NOT NULL,
                    token INTEGER NOT NULL,
                    PRIMARY KEY (signature, photoID)
                ) WITHOUT ROWID;
                INSERT INTO vector_token SELECT signature, photoID, random() FROM embedding;
                CREATE TRIGGER embedding_stored AFTER INSERT ON embedding BEGIN
                    UPDATE vector_mark SET mark = random();
                    INSERT OR REPLACE INTO vector_token VALUES (NEW.signature, NEW.photoID, random());
                END;
                CREATE TRIGGER embedding_changed AFTER UPDATE ON embedding BEGIN
                    UPDATE vector_mark SET mark = random();
                    DELETE FROM vector_token WHERE signature = OLD.signature AND photoID = OLD.photoID;
                    INSERT OR REPLACE INTO vector_token VALUES (NEW.signature, NEW.photoID, random());
                END;
                CREATE TRIGGER embedding_removed AFTER DELETE ON embedding BEGIN
                    UPDATE vector_mark SET mark = random(), removed = removed + 1;
                    DELETE FROM vector_token WHERE signature = OLD.signature AND photoID = OLD.photoID;
                END;
                """)
        }
        return migrator
    }
}
