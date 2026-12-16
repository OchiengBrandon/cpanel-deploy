<?php
// Serves $E2E_DOCROOT (default the Smart Ops domain) like Apache: the link is followed per request.
clearstatcache(true); // Apache resolves each request's path afresh
$doc = realpath(getenv('E2E_DOCROOT') ?: '/home/navipos/smartops.navipos.co.ke/public');
if ($doc === false) { http_response_code(404); echo 'document root missing'; return; }
$path = rawurldecode(parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH));
$file = realpath($doc.$path);
if ($file !== false && is_file($file) && str_starts_with($file, '/home/navipos/')) {
    if (str_ends_with($file, '.php')) { chdir(dirname($file)); $_SERVER['SCRIPT_FILENAME'] = $file; require $file; return; }
    header('Content-Type: '.(mime_content_type($file) ?: 'application/octet-stream')); readfile($file); return;
}
chdir($doc);
$_SERVER['SCRIPT_FILENAME'] = $doc.'/index.php';
$_SERVER['SCRIPT_NAME'] = '/index.php';
require $doc.'/index.php';
