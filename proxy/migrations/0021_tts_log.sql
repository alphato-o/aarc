-- One row per /tts request: which cached take answered which line, and when.
-- The B-roll capture rebuilds a race's audio from this when the phone's own
-- upload of line MP3s is incomplete (Tianjin: 55 of 447 arrived).
CREATE TABLE IF NOT EXISTS tts_log (
    at INTEGER NOT NULL,
    voice_id TEXT NOT NULL,
    text TEXT NOT NULL,
    cache_key TEXT NOT NULL,
    hit INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS tts_log_voice_at ON tts_log (voice_id, at);
