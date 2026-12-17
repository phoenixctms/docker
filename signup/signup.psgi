# Signup as PSGI application for Starman (see CMD in the Dockerfile): several worker processes and a read timeout, so a
# slow or idle connection does not block the other visitors.
use Dancer ':syntax';

set apphandler => 'PSGI';
set environment => 'production';

my $file = '/ctsms/bulk_processor/CTSMS/BulkProcessor/Projects/WebApps/Signup/app.pl';
my $app = do($file);
die("$file: " . ($@ || $!)) unless ref($app) eq 'CODE';
$app;
