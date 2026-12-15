<?php
// Strażnik – API zdalnego panelu (MySQL). iPad synchronizuje się akcją "sync", przeglądarka używa konta i sesji w ciasteczku.
declare(strict_types=1);
define('SZ_API', 1);
require __DIR__ . '/lib.php';

header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store');
header('X-Content-Type-Options: nosniff');
header('X-Frame-Options: DENY');
header('Referrer-Policy: no-referrer');

if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'POST') sz_fail(405, 'Tylko POST.');
$raw = file_get_contents('php://input', false, null, 0, SZ_MAX_BODY + 1);
if ($raw === false || strlen($raw) > SZ_MAX_BODY) sz_fail(413, 'Za duże zapytanie.');
$req = json_decode($raw, true);
if (!is_array($req)) sz_fail(400, 'Niepoprawny JSON.');

$action = (string)($req['action'] ?? '');
$db = sz_db();
$now = sz_now();

// Akcje przeglądarki muszą przyjść z naszej strony (ochrona przed CSRF obok SameSite=Strict).
if ($action !== 'sync') {
    $xr = $_SERVER['HTTP_X_REQUESTED_WITH'] ?? '';
    if ($xr !== 'Straznik') sz_fail(403, 'Niedozwolone zapytanie.');
}

function device_for_user(PDO $db, int $userId, string $code, bool $lock = false): array {
    $st = $db->prepare('SELECT * FROM sz_devices WHERE code = ? AND user_id = ?' . ($lock ? ' FOR UPDATE' : ''));
    $st->execute([$code, $userId]);
    $d = $st->fetch();
    if (!$d) sz_fail(404, 'Nie masz takiego iPada na koncie.');
    return $d;
}

switch ($action) {

// ================= iPad =================
case 'sync': {
    $code = sz_device_code($req['device'] ?? '');
    $token = (string)($req['token'] ?? '');
    if (!preg_match('/^[0-9a-f]{64}$/', $token)) sz_fail(400, 'Niepoprawny token.');
    $th = hash('sha256', $token);
    $db->beginTransaction();
    $st = $db->prepare('SELECT * FROM sz_devices WHERE code = ? FOR UPDATE');
    $st->execute([$code]);
    $d = $st->fetch();
    if (!$d) {
        $db->prepare('INSERT INTO sz_devices (code, token_hash, rev, created_at) VALUES (?, ?, 0, ?)')->execute([$code, $th, $now]);
        $d = ['code' => $code, 'token_hash' => $th, 'rev' => 0, 'config' => null];
    } elseif (!hash_equals((string)$d['token_hash'], $th)) {
        $db->rollBack();
        sz_fail(403, 'Ten kod urządzenia należy do innego iPada. Wygeneruj nowy kod w Ustawieniach.');
    }
    $serverRev = (int)$d['rev'];
    $serverCfg = sz_json_decode($d['config']);
    $clientRev = (int)($req['rev'] ?? 0);
    $resp = ['ok' => true];
    $newCfg = null;
    if (is_array($req['config'] ?? null) && ($serverCfg === null || $clientRev > $serverRev)) {
        $newCfg = $req['config'];
        $serverRev = $clientRev;
    } elseif ($serverCfg !== null && $serverRev > $clientRev) {
        $resp['config'] = $serverCfg;
    }
    $resp['rev'] = $serverRev;
    $sets = ['seen_at = ?', 'rev = ?'];
    $vals = [$now, $serverRev];
    if ($newCfg !== null) { $sets[] = 'config = ?'; $vals[] = sz_json_encode($newCfg); }
    if (is_array($req['usage'] ?? null)) { $sets[] = 'usage_json = ?'; $vals[] = sz_json_encode($req['usage']); }
    if (is_array($req['apps'] ?? null)) { $sets[] = 'apps = ?'; $vals[] = sz_json_encode(array_slice($req['apps'], 0, 1000)); }
    if (isset($req['version'])) { $sets[] = 'version = ?'; $vals[] = substr((string)$req['version'], 0, 20); }
    $vals[] = $code;
    $db->prepare('UPDATE sz_devices SET ' . implode(', ', $sets) . ' WHERE code = ?')->execute($vals);
    $db->commit();
    sz_out(200, $resp);
}

// ================= konto =================
case 'register': {
    if (empty(sz_config()['allow_registration'])) sz_fail(403, 'Rejestracja jest wyłączona.');
    if (sz_limited('register', sz_ip(), 10, 3600)) sz_fail(429, 'Za dużo prób. Spróbuj za godzinę.');
    $email = strtolower(trim((string)($req['email'] ?? '')));
    $pass = (string)($req['password'] ?? '');
    if (!filter_var($email, FILTER_VALIDATE_EMAIL) || strlen($email) > 190) sz_fail(400, 'Podaj poprawny adres e-mail.');
    if (strlen($pass) < 8) sz_fail(400, 'Hasło musi mieć co najmniej 8 znaków.');
    sz_record_fail('register', sz_ip());
    $st = $db->prepare('SELECT id FROM sz_users WHERE email = ?');
    $st->execute([$email]);
    if ($st->fetch()) sz_fail(409, 'Konto z tym adresem już istnieje. Zaloguj się.');
    $db->prepare('INSERT INTO sz_users (email, pass_hash, created_at) VALUES (?, ?, ?)')
       ->execute([$email, password_hash($pass, PASSWORD_DEFAULT), $now]);
    sz_start_session((int)$db->lastInsertId(), !empty($req['remember']));
    sz_out(200, ['ok' => true]);
}

case 'login': {
    $email = strtolower(trim((string)($req['email'] ?? '')));
    $pass = (string)($req['password'] ?? '');
    if (sz_limited('login-ip', sz_ip(), 30, 3600)) sz_fail(429, 'Za dużo prób z tej sieci. Spróbuj za godzinę.');
    if (sz_limited('login', $email, 5, 900)) sz_fail(429, 'Za dużo błędnych haseł. Spróbuj za 15 minut.');
    $st = $db->prepare('SELECT id, pass_hash FROM sz_users WHERE email = ?');
    $st->execute([$email]);
    $u = $st->fetch();
    if (!$u || !password_verify($pass, $u['pass_hash'])) {
        sz_record_fail('login', $email);
        sz_record_fail('login-ip', sz_ip());
        sz_fail(403, 'Błędny e-mail lub hasło.');
    }
    if (password_needs_rehash($u['pass_hash'], PASSWORD_DEFAULT)) {
        $db->prepare('UPDATE sz_users SET pass_hash = ? WHERE id = ?')->execute([password_hash($pass, PASSWORD_DEFAULT), $u['id']]);
    }
    sz_clear_fails('login', $email);
    sz_start_session((int)$u['id'], !empty($req['remember']));
    sz_out(200, ['ok' => true]);
}

case 'logout': {
    $u = sz_current_user();
    if ($u) $db->prepare('DELETE FROM sz_sessions WHERE id = ?')->execute([$u['session_id']]);
    sz_set_cookie('', 1);
    sz_out(200, ['ok' => true]);
}

case 'logout_all': {
    $u = sz_require_user();
    $db->prepare('DELETE FROM sz_sessions WHERE user_id = ?')->execute([$u['id']]);
    sz_set_cookie('', 1);
    sz_out(200, ['ok' => true]);
}

case 'change_password': {
    $u = sz_require_user();
    $old = (string)($req['old'] ?? '');
    $new = (string)($req['new'] ?? '');
    if (strlen($new) < 8) sz_fail(400, 'Nowe hasło musi mieć co najmniej 8 znaków.');
    if (sz_limited('chpass', (string)$u['id'], 5, 900)) sz_fail(429, 'Za dużo prób. Spróbuj za 15 minut.');
    $st = $db->prepare('SELECT pass_hash FROM sz_users WHERE id = ?');
    $st->execute([$u['id']]);
    if (!password_verify($old, (string)$st->fetchColumn())) {
        sz_record_fail('chpass', (string)$u['id']);
        sz_fail(403, 'Obecne hasło jest błędne.');
    }
    $db->prepare('UPDATE sz_users SET pass_hash = ? WHERE id = ?')->execute([password_hash($new, PASSWORD_DEFAULT), $u['id']]);
    // Wyloguj inne urządzenia, zostaw bieżącą sesję.
    $db->prepare('DELETE FROM sz_sessions WHERE user_id = ? AND id <> ?')->execute([$u['id'], $u['session_id']]);
    sz_out(200, ['ok' => true]);
}

case 'me': {
    $u = sz_current_user();
    if (!$u) sz_out(200, ['ok' => true, 'user' => null, 'registration' => !empty(sz_config()['allow_registration'])]);
    $st = $db->prepare('SELECT code, name, seen_at, version FROM sz_devices WHERE user_id = ? ORDER BY created_at');
    $st->execute([$u['id']]);
    $devices = [];
    foreach ($st->fetchAll() as $d) {
        $devices[] = ['code' => $d['code'], 'name' => $d['name'] ?: '', 'seen' => (int)$d['seen_at'], 'version' => $d['version'] ?: ''];
    }
    sz_out(200, ['ok' => true, 'user' => ['email' => $u['email']], 'devices' => $devices, 'now' => $now]);
}

// ================= iPady na koncie =================
case 'pair': {
    $u = sz_require_user();
    $code = sz_device_code($req['device'] ?? '');
    if (sz_limited('pair-ip', sz_ip(), 30, 3600) || sz_limited('pair', $code, 5, 900)) sz_fail(429, 'Za dużo prób. Spróbuj za 15 minut.');
    $st = $db->prepare('SELECT user_id, config FROM sz_devices WHERE code = ?');
    $st->execute([$code]);
    $d = $st->fetch();
    $cfg = $d ? sz_json_decode($d['config']) : null;
    if (!$d || empty($cfg['pins']['3'])) {
        sz_record_fail('pair-ip', sz_ip());
        sz_fail(404, 'Nie znaleziono iPada. Włącz „Zdalny panel” w Ustawieniach → Strażnik i poczekaj minutę.');
    }
    $pin = (string)($req['pin'] ?? '');
    if (!sz_valid_pin($pin) || !hash_equals((string)$cfg['pins']['3'], sz_pin_hash($pin))) {
        sz_record_fail('pair', $code);
        sz_record_fail('pair-ip', sz_ip());
        sz_fail(403, 'Błędny kod admina tego iPada.');
    }
    if ($d['user_id'] !== null && (int)$d['user_id'] !== (int)$u['id']) {
        sz_fail(409, 'Ten iPad jest już przypisany do innego konta. Na iPadzie wygeneruj nowy kod urządzenia.');
    }
    sz_clear_fails('pair', $code);
    $name = sz_cut((string)($req['name'] ?? ''), 60);
    $db->prepare('UPDATE sz_devices SET user_id = ?, name = ? WHERE code = ?')->execute([$u['id'], $name !== '' ? $name : 'iPad', $code]);
    sz_out(200, ['ok' => true]);
}

case 'unpair': {
    $u = sz_require_user();
    $code = sz_device_code($req['device'] ?? '');
    $db->prepare('UPDATE sz_devices SET user_id = NULL WHERE code = ? AND user_id = ?')->execute([$code, $u['id']]);
    sz_out(200, ['ok' => true]);
}

case 'rename_device': {
    $u = sz_require_user();
    $code = sz_device_code($req['device'] ?? '');
    $name = sz_cut((string)($req['name'] ?? ''), 60);
    if ($name === '') sz_fail(400, 'Podaj nazwę.');
    $db->prepare('UPDATE sz_devices SET name = ? WHERE code = ? AND user_id = ?')->execute([$name, $code, $u['id']]);
    sz_out(200, ['ok' => true]);
}

case 'get': {
    $u = sz_require_user();
    $d = device_for_user($db, (int)$u['id'], sz_device_code($req['device'] ?? ''));
    sz_out(200, [
        'ok' => true,
        'rev' => (int)$d['rev'],
        'name' => $d['name'] ?: 'iPad',
        'config' => sz_public_config(sz_json_decode($d['config'])),
        'usage' => sz_json_decode($d['usage_json']) ?: new stdClass(),
        'apps' => sz_json_decode($d['apps']) ?: [],
        'seen' => (int)$d['seen_at'],
        'now' => $now,
        'version' => $d['version'] ?: '',
    ]);
}

case 'save': {
    $u = sz_require_user();
    $code = sz_device_code($req['device'] ?? '');
    $cfg = $req['config'] ?? null;
    if (!is_array($cfg)) sz_fail(400, 'Brak ustawień.');
    $db->beginTransaction();
    $d = device_for_user($db, (int)$u['id'], $code, true);
    if ((int)($req['baseRev'] ?? -1) !== (int)$d['rev']) {
        $db->rollBack();
        sz_fail(409, 'Ustawienia zmieniły się w międzyczasie (np. na iPadzie). Panel odświeży dane.');
    }
    $old = sz_json_decode($d['config']) ?: [];
    unset($cfg['pinsSet']);
    $pins = (array)($old['pins'] ?? []);
    foreach ((array)($req['newPins'] ?? []) as $level => $pin) {
        $level = (string)$level;
        if (!in_array($level, ['1', '2', '3'], true)) continue;
        $pin = (string)$pin;
        if ($pin === '') {
            if ($level === '3') { $db->rollBack(); sz_fail(400, 'Kodu admina nie można usunąć.'); }
            unset($pins[$level]);
            continue;
        }
        if (!sz_valid_pin($pin)) { $db->rollBack(); sz_fail(400, 'Kod musi mieć od 4 do 8 cyfr.'); }
        $pins[$level] = sz_pin_hash($pin);
    }
    $vals = array_values(array_filter($pins));
    if (count($vals) !== count(array_unique($vals))) { $db->rollBack(); sz_fail(400, 'Każdy poziom musi mieć inny kod.'); }
    $cfg['pins'] = $pins;
    $rev = (int)$d['rev'] + 1;
    $cfg['rev'] = $rev;
    $db->prepare('UPDATE sz_devices SET config = ?, rev = ? WHERE id = ?')->execute([sz_json_encode($cfg), $rev, $d['id']]);
    $db->commit();
    sz_out(200, ['ok' => true, 'rev' => $rev, 'config' => sz_public_config($cfg)]);
}

default:
    sz_fail(400, 'Nieznana akcja.');
}
