use strict;
use warnings;
use IO::Socket::INET;
use Time::HiRes qw(sleep);
$|=1;
my $listener = IO::Socket::INET->new(LocalAddr=>'127.0.0.1',LocalPort=>18765,Listen=>5,ReuseAddr=>1,Proto=>'tcp') or die "Servidor local: $!\n";
print "Servidor de teste em http://127.0.0.1:18765 (Ctrl+C para sair)\n";
while (my $client=$listener->accept()) {
    $client->autoflush(1);
    my $first=<$client> // '';
    my $length=0;
    while (defined(my $line=<$client>)) {
        last if $line =~ /^\r?\n$/;
        $length=$1 if $line =~ /^Content-Length:\s*(\d+)\s*$/i;
    }
    my $body='';
    if ($length > 4096) { close $client; next; }
    while (length($body)<$length) { my $n=read($client,my $chunk,$length-length($body)); last unless $n; $body.=$chunk; }
    my ($status,$response)=('404 Not Found','{"demo":false}');
    if ($first =~ m{^POST /demo/submit HTTP/1\.[01]\r?$} && $body =~ /\Ateste local \d{1,3}\z/) {
        print "POST teste recebido: $body\n";
        sleep 1.2; # Deliberate delay demonstrates independence.
        ($status,$response)=('200 OK','{"demo":true,"received":true}');
    } elsif ($first =~ m{^GET /demo/status HTTP/1\.[01]\r?$}) {
        print "GET status de teste\n";
        ($status,$response)=('200 OK','{"demo":true,"status":"ready"}');
    }
    print $client "HTTP/1.1 $status\r\nContent-Type: application/json\r\nContent-Length: ".length($response)."\r\nConnection: close\r\n\r\n$response";
    close $client;
}
