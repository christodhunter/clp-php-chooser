<?php
// clp-php-chooser: nginx auth_request target, run by the panel's own PHP-FPM pool (user clp).
// 200 = fully authenticated CloudPanel admin, 403 = anything else (never 401: nginx maps only 403 to the /login
// redirect, so a 401 for missing panel basic-auth credentials stays a 401).
// Never unserialize()s: the session file is parsed by a tiny non-instantiating reader.
// Fails closed: any parse problem is a 403.

const SESS_DIR = '/home/clp/htdocs/app/files/var/sessions/';
const MAX_AGE = 86400;           // gc_maxlifetime of the panel
const MAX_BYTES = 262144;

function out(int $code, ?string $actor = null): never {
    http_response_code($code);
    header('Cache-Control: no-store');
    // Audit data only (never used for authorization): nginx copies it with auth_request_set and overwrites any
    // client-supplied X-Phpctl-User. Only a name that passes the strict pattern is ever emitted.
    if ($code === 200 && $actor !== null && preg_match('/^[A-Za-z0-9._@+-]{1,64}$/D', $actor)) header('X-Phpctl-User: ' . $actor);
    exit;
}

function su_parse(string $s, int &$i, int $depth = 0) {
    if ($depth > 24 || $i >= strlen($s)) throw new RuntimeException('depth/eof');
    $t = $s[$i];
    switch ($t) {
        case 'N': if (substr($s, $i, 2) !== 'N;') throw new RuntimeException('N'); $i += 2; return null;
        case 'b': if (!preg_match('/\Gb:([01]);/', $s, $m, 0, $i)) throw new RuntimeException('b'); $i += strlen($m[0]); return $m[1] === '1';
        case 'i': if (!preg_match('/\Gi:(-?\d{1,18});/', $s, $m, 0, $i)) throw new RuntimeException('i'); $i += strlen($m[0]); return (int)$m[1];
        case 'd': if (!preg_match('/\Gd:([-+0-9.eE]+|NAN|INF|-INF);/', $s, $m, 0, $i)) throw new RuntimeException('d'); $i += strlen($m[0]); return (float)$m[1];
        case 's':
            if (!preg_match('/\Gs:(\d{1,9}):"/', $s, $m, 0, $i)) throw new RuntimeException('s');
            $len = (int)$m[1]; $st = $i + strlen($m[0]);
            if ($st + $len + 2 > strlen($s) || substr($s, $st + $len, 2) !== '";') throw new RuntimeException('s-len');
            $i = $st + $len + 2; return substr($s, $st, $len);
        case 'a':
            if (!preg_match('/\Ga:(\d{1,6}):\{/', $s, $m, 0, $i)) throw new RuntimeException('a');
            $i += strlen($m[0]); $n = (int)$m[1]; $arr = [];
            for ($k = 0; $k < $n; $k++) { $key = su_parse($s, $i, $depth + 1); $arr[$key] = su_parse($s, $i, $depth + 1); }
            if (($s[$i] ?? '') !== '}') throw new RuntimeException('a-end'); $i++; return $arr;
        case 'O':
            if (!preg_match('/\GO:(\d{1,4}):"/', $s, $m, 0, $i)) throw new RuntimeException('O');
            $len = (int)$m[1]; $st = $i + strlen($m[0]);
            if (substr($s, $st + $len, 2) !== '":') throw new RuntimeException('O-name');
            $cls = substr($s, $st, $len); $i = $st + $len + 2;
            if (!preg_match('/\G(\d{1,6}):\{/', $s, $m, 0, $i)) throw new RuntimeException('O-n');
            $i += strlen($m[0]); $n = (int)$m[1]; $props = ['__class' => $cls];
            for ($k = 0; $k < $n; $k++) {
                $key = su_parse($s, $i, $depth + 1);
                $key = is_string($key) ? preg_replace('/^\0[^\0]*\0/', '', $key) : $key;   // unmangle private/protected
                $props[$key] = su_parse($s, $i, $depth + 1);
            }
            if (($s[$i] ?? '') !== '}') throw new RuntimeException('O-end'); $i++; return $props;
    }
    throw new RuntimeException('type');   // E:, C:, r:, R:, S: ... are not expected: fail closed
}

// "key|serialized" repeated (session.serialize_handler=php)
function session_attrs(string $raw): array {
    $i = 0; $n = strlen($raw); $res = [];
    while ($i < $n) {
        $p = strpos($raw, '|', $i);
        if ($p === false || $p - $i > 64) throw new RuntimeException('key');
        $key = substr($raw, $i, $p - $i); $i = $p + 1;
        $res[$key] = su_parse($raw, $i);
    }
    return $res;
}

function is_full_admin(array $sess): bool {
    $a = $sess['_sf2_attributes'] ?? null;
    if (!is_array($a) || !is_string($a['_security_main'] ?? null)) return false;
    $j = 0; $tok = su_parse($a['_security_main'], $j);
    if (!is_array($tok) || !preg_match('/Token$/', (string)($tok['__class'] ?? '')) || ($tok[0] ?? null) !== 'main') return false;
    $d = $tok[1] ?? null;                         // [0 => user, 1 => authenticated, 2 => attributes, 3 => ?, 4 => roles]
    if (!is_array($d) || ($d[1] ?? null) !== true) return false;
    $u = $d[0] ?? null;
    if (!is_array($u) || ($u['__class'] ?? '') !== 'App\\Entity\\User') return false;
    if (($u['role'] ?? null) !== 'ROLE_ADMIN') return false;
    if (($u['status'] ?? null) !== true) return false;
    // 2FA: the panel keeps mfaAuthenticated=false in the session until the TOTP code is accepted
    $mfa = array_key_exists('mfaAuthenticated', $a) ? $a['mfaAuthenticated'] : null;
    if ($mfa !== null && $mfa !== true) return false;
    if (($u['mfa'] ?? false) === true && $mfa !== true) return false;
    return true;
}

// audit name of the (already verified) admin: the panel user name, else "id:<n>", else "unknown"
function admin_actor(array $sess): string {
    try {
        $a = $sess['_sf2_attributes'] ?? [];
        $j = 0; $tok = su_parse($a['_security_main'], $j);
        $u = $tok[1][0] ?? [];
        $n = $u['userName'] ?? null;
        if (is_string($n) && preg_match('/^[A-Za-z0-9._@+-]{1,64}$/D', $n)) return $n;
        if (is_int($u['id'] ?? null)) return 'id:' . $u['id'];
    } catch (Throwable $e) {
    }
    return 'unknown';
}

$hdr = $_SERVER['HTTP_COOKIE'] ?? '';
$vals = [];
foreach (explode(';', $hdr) as $part) {
    $kv = explode('=', trim($part), 2);
    if ($kv[0] === 'cloudpanel') $vals[] = $kv[1] ?? '';
}
if (count($vals) !== 1 || $vals[0] === '') out(403);
$id = $vals[0];
if (!preg_match('/^[a-z0-9,-]{20,64}$/D', $id)) out(403);

$path = SESS_DIR . 'sess_' . $id;                 // built only from the validated id
$st = @stat($path);
if ($st === false || !is_file($path) || is_link($path)) out(403);
if (time() - $st['mtime'] > MAX_AGE || $st['size'] > MAX_BYTES || $st['size'] < 50) out(403);
$raw = @file_get_contents($path, false, null, 0, MAX_BYTES);
if (!is_string($raw)) out(403);
$actor = null;
try {
    $sess = session_attrs($raw);
    $ok = is_full_admin($sess);
    if ($ok) $actor = admin_actor($sess);
} catch (Throwable $e) {
    $ok = false;
}
out($ok ? 200 : 403, $actor);
