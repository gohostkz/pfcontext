<?php
// Test-only model of FreeBSD lockf(1) (releng/15.0 usr.bin/lockf/lockf.c) for Linux hosts, so that
// lock.sh takes its lockf branch outside pfSense. Run as: php lockf_freebsd_model.php <lockf args>.
//  fd mode (numeric operand, no command): flock(fd, LOCK_EX|LOCK_NB) retried until -t expires (no -t:
//      until it succeeds); exit 0 leaves the lock on the caller's open file description.
//  command mode: the lock is held ONLY by lockf; the child does not inherit the lock fd (close-on-exec);
//      SIGINT/SIGQUIT ignored by lockf, default in the child; SIGTERM kills lockf (the lock goes with it).
//      Without -k the lock file is removed after the command, as FreeBSD does.
// Exit codes: 75 lock not obtained in time, 64 usage, 69 -n and no file, 71 fork/exec failure,
// otherwise the command's exit code (128+N for a signal).
// Needs pcntl only in command mode.
$args = array_slice($argv, 1);
$wait = null;
$keep = false;
$nocreate = false;
while ($args && $args[0] !== '' && $args[0][0] === '-' && $args[0] !== '-') {
    $a = array_shift($args);
    if ($a === '-t') {
        if (!$args) { exit(64); }
        $wait = (int)array_shift($args);
    } elseif (strncmp($a, '-t', 2) === 0) {
        $wait = (int)substr($a, 2);
    } else {
        foreach (str_split(substr($a, 1)) as $c) {
            if (strpos('knsTpw', $c) === false) { exit(64); }
            if ($c === 'k') { $keep = true; }
            if ($c === 'n') { $nocreate = true; }
        }
    }
}
if (!$args) { exit(64); }
$name = array_shift($args);

// Take the lock on stream $fp, polling every 10 ms. Returns: true when held, false on timeout.
function model_lock($fp, $wait) {
    $deadline = $wait === null ? null : microtime(true) + $wait;
    while (!flock($fp, LOCK_EX | LOCK_NB)) {
        if ($wait === 0 || ($deadline !== null && microtime(true) >= $deadline)) { return false; }
        usleep(10000);
    }
    return true;
}

if (!$args && preg_match('/^[0-9]+$/', $name)) {
    $fp = @fopen('php://fd/' . $name, 'r');
    if ($fp === false) { exit(71); }
    exit(model_lock($fp, $wait) ? 0 : 75);
}
if (!$args) { exit(64); }
if ($nocreate && !file_exists($name)) { exit(69); }
// 'e': close-on-exec, so the command never holds the lock.
$fp = @fopen($name, 'ce');
if ($fp === false) { exit(73); }
if (!model_lock($fp, $wait)) { exit(75); }
if (!function_exists('pcntl_fork')) { exit(71); }
pcntl_signal(SIGINT, SIG_IGN);
pcntl_signal(SIGQUIT, SIG_IGN);
$pid = pcntl_fork();
if ($pid < 0) { exit(71); }
if ($pid === 0) {
    pcntl_signal(SIGINT, SIG_DFL);
    pcntl_signal(SIGQUIT, SIG_DFL);
    $cmd = array_shift($args);
    $path = $cmd;
    if (strpos($cmd, '/') === false) {
        $path = '';
        foreach (explode(':', (string)getenv('PATH')) as $dir) {
            if ($dir !== '' && is_file("$dir/$cmd") && is_executable("$dir/$cmd")) { $path = "$dir/$cmd"; break; }
        }
    }
    if ($path !== '') { @pcntl_exec($path, $args); }
    exit(71);
}
$st = 0;
while (pcntl_waitpid($pid, $st) === -1) {
    if (pcntl_get_last_error() !== PCNTL_EINTR) { $st = 0; break; }
}
if (!$keep) { @unlink($name); }
exit(pcntl_wifsignaled($st) ? 128 + pcntl_wtermsig($st) : pcntl_wexitstatus($st));
