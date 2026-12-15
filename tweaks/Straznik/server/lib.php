<?php
// Strażnik – wspólne funkcje serwera: baza MySQL, sesje, limity prób. Zgodne z PHP 7.0+.

if (!defined('SZ_API')) { http_response_code(403); exit; }

const SZ_PIN_SALT = 'straznik-v1:';
const SZ_MAX_BODY = 262144;              // 256 KB
const SZ_SESSION_SHORT = 43200;          // 12 h
const SZ_SESSION_LONG = 2592000;         // 30 dni („Zapamiętaj mnie”)
const SZ_COOKIE = 'sz_session';

function sz_config(): array {
    static $cfg = null;
    if ($cfg === null) {
        $file = __DIR__ . '/config.php';
        if (!is_file($file)) sz_fail(500, 'Brak pliku config.php. Skopiuj config.example.php jako config.php i wpisz dane bazy.');
        $cfg = require $file;
    }
    return $cfg;
}

function sz_out(int $code, array $data) {
    http_response_code($code);
    echo json_encode($data, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    exit;
}

function sz_fail(int $code, string $msg) { sz_out($code, ['ok' => false, 'error' => $msg]); }

function sz_db(): PDO {
    static $pdo = null;
    if ($pdo) return $pdo;
    $c = sz_config();
    try {
        $pdo = new PDO('mysql:host=' . $c['db_host'] . ';dbname=' . $c['db_name'] . ';charset=utf8mb4', $c['db_user'], $c['db_pass'], [
            PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
            PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
            PDO::ATTR_EMULATE_PREPARES => false,
        ]);
    } catch (PDOException $e) {
        sz_fail(500, 'Nie można połączyć się z bazą danych. Sprawdź dane w config.php.');
    }
    sz_schema($pdo);
    return $pdo;
}

// Tabele tworzą się same przy pierwszym zapytaniu.
function sz_schema(PDO $db) {
    $db->exec("CREATE TABLE IF NOT EXISTS sz_users (
        id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
        email VARCHAR(190) NOT NULL UNIQUE,
        pass_hash VARCHAR(255) NOT NULL,
        created_at INT UNSIGNED NOT NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4");
    $db->exec("CREATE TABLE IF NOT EXISTS sz_sessions (
        id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
        user_id INT UNSIGNED NOT NULL,
        token_hash CHAR(64) NOT NULL UNIQUE,
        expires_at INT UNSIGNED NOT NULL,
        created_at INT UNSIGNED NOT NULL,
        KEY (user_id),
        CONSTRAINT fk_sz_sess_user FOREIGN KEY (user_id) REFERENCES sz_users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4");
    $db->exec("CREATE TABLE IF NOT EXISTS sz_devices (
        id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
        code CHAR(8) NOT NULL UNIQUE,
        token_hash CHAR(64) NOT NULL,
        user_id INT UNSIGNED NULL,
        name VARCHAR(60) NULL,
        rev INT NOT NULL DEFAULT 0,
        config MEDIUMTEXT NULL,
        usage_json MEDIUMTEXT NULL,
        apps MEDIUMTEXT NULL,
        version VARCHAR(20) NULL,
        seen_at INT UNSIGNED NULL,
        created_at INT UNSIGNED NOT NULL,
        KEY (user_id),
        CONSTRAINT fk_sz_dev_user FOREIGN KEY (user_id) REFERENCES sz_users(id) ON DELETE SET NULL
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4");
    $db->exec("CREATE TABLE IF NOT EXISTS sz_attempts (
        id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
        kind VARCHAR(20) NOT NULL,
        key_hash CHAR(64) NOT NULL,
        at INT UNSIGNED NOT NULL,
        KEY (kind, key_hash, at)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4");
}

function sz_now(): int { return time(); }

function sz_ip(): string { return (string)($_SERVER['REMOTE_ADDR'] ?? 'x'); }

// Limit błędnych prób: $max porażek w oknie $window sekund.
function sz_limited(string $kind, string $key, int $max, int $window): bool {
    $st = sz_db()->prepare('SELECT COUNT(*) FROM sz_attempts WHERE kind = ? AND key_hash = ? AND at > ?');
    $st->execute([$kind, hash('sha256', $key), sz_now() - $window]);
    return (int)$st->fetchColumn() >= $max;
}

function sz_record_fail(string $kind, string $key) {
    $db = sz_db();
    $db->prepare('INSERT INTO sz_attempts (kind, key_hash, at) VALUES (?, ?, ?)')->execute([$kind, hash('sha256', $key), sz_now()]);
    if (mt_rand(1, 50) === 1) $db->prepare('DELETE FROM sz_attempts WHERE at < ?')->execute([sz_now() - 86400]);
}

function sz_clear_fails(string $kind, string $key) {
    sz_db()->prepare('DELETE FROM sz_attempts WHERE kind = ? AND key_hash = ?')->execute([$kind, hash('sha256', $key)]);
}

function sz_https(): bool {
    return (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off')
        || (($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https');
}

function sz_set_cookie(string $value, int $expires) {
    $path = rtrim(dirname($_SERVER['SCRIPT_NAME'] ?? '/'), '/') . '/';
    $secure = sz_https() ? '; Secure' : '';
    $exp = $expires ? '; Expires=' . gmdate('D, d M Y H:i:s', $expires) . ' GMT' : '';
    header('Set-Cookie: ' . SZ_COOKIE . '=' . $value . $exp . '; Path=' . $path . '; HttpOnly; SameSite=Strict' . $secure, false);
}

function sz_start_session(int $userId, bool $remember) {
    $token = bin2hex(random_bytes(32));
    $exp = sz_now() + ($remember ? SZ_SESSION_LONG : SZ_SESSION_SHORT);
    $db = sz_db();
    $db->prepare('INSERT INTO sz_sessions (user_id, token_hash, expires_at, created_at) VALUES (?, ?, ?, ?)')
       ->execute([$userId, hash('sha256', $token), $exp, sz_now()]);
    $db->prepare('DELETE FROM sz_sessions WHERE expires_at < ?')->execute([sz_now()]);
    sz_set_cookie($token, $remember ? $exp : 0);
}

function sz_current_user() {
    $token = (string)($_COOKIE[SZ_COOKIE] ?? '');
    if (!preg_match('/^[0-9a-f]{64}$/', $token)) return null;
    $st = sz_db()->prepare('SELECT u.id, u.email, s.id AS session_id FROM sz_sessions s JOIN sz_users u ON u.id = s.user_id WHERE s.token_hash = ? AND s.expires_at > ?');
    $st->execute([hash('sha256', $token), sz_now()]);
    $u = $st->fetch();
    return $u ?: null;
}

function sz_require_user(): array {
    $u = sz_current_user();
    if (!$u) sz_fail(401, 'Zaloguj się.');
    return $u;
}

function sz_pin_hash(string $pin): string { return hash('sha256', SZ_PIN_SALT . $pin); }
function sz_valid_pin(string $pin): bool { return (bool)preg_match('/^[0-9]{4,8}$/', $pin); }

function sz_device_code($v): string {
    $c = strtoupper(preg_replace('/[^A-Za-z0-9]/', '', (string)$v));
    if (!preg_match('/^[A-Z2-9]{8}$/', $c)) sz_fail(400, 'Niepoprawny kod urządzenia.');
    return $c;
}

function sz_json_decode($s) {
    if ($s === null || $s === '') return null;
    $v = json_decode((string)$s, true);
    return is_array($v) ? $v : null;
}

function sz_json_encode($v): string { return json_encode($v, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES); }

// Ustawienia bez skrótów kodów – tego przeglądarka nie dostaje.
function sz_public_config($cfg): array {
    $cfg = is_array($cfg) ? $cfg : [];
    $pins = (array)($cfg['pins'] ?? []);
    unset($cfg['pins']);
    $cfg['pinsSet'] = ['1' => !empty($pins['1']), '2' => !empty($pins['2']), '3' => !empty($pins['3'])];
    return $cfg;
}

function sz_cut(string $s, int $len): string {
    $s = trim($s);
    return function_exists('mb_substr') ? mb_substr($s, 0, $len, 'UTF-8') : substr($s, 0, $len);
}
