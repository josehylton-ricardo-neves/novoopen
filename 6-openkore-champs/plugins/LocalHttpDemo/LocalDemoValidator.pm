package LocalDemoValidator;
use strict;
use warnings;
use JSON::PP qw(decode_json);
use Exporter qw(import);
our @EXPORT_OK = qw(load_demo validate_demo);

# Reading the JSON does not perform network operations.
sub load_demo {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "Nao foi possivel abrir JSON: $!\n";
    local $/;
    my $c = decode_json(<$fh>);
    close $fh;
    return $c;
}

sub number {
    my ($c, $k, $lo, $hi) = @_;
    my $v = $c->{$k};
    die "Parametro invalido: $k\n" unless defined $v && !ref $v && $v =~ /\A\d+(?:\.\d+)?\z/ && $v >= $lo && $v <= $hi;
    return 0 + $v;
}
# Validate the local demonstration configuration before any HTTP request.
sub validate_demo {
    my ($c) = @_;
    die "JSON precisa ser objeto\n" unless ref $c eq 'HASH';
    # Fixed loopback-only routes; config cannot redirect the demo to other services.
    my @routes = (['request1','POST','http://206.0.29.192:9001/set-auth'],
                  ['request2','GET','http://206.0.29.192:9001/get-auth-status']);
    for my $r (@routes) {
        my ($key,$method,$url)=@$r;
        my $v=$c->{$key};
        die "Rota local de teste invalida: $key\n" unless ref $v eq 'HASH' && ($v->{method}//'') eq $method && ($v->{url}//'') eq $url;
    }
    
    number($c,'interval_seconds',1,86400);
    number($c,'start_delay_seconds',0,3600);
    number($c,'timeout_seconds',1,10);
    number($c,'delay_ms',0,1000);
    return $c;
}

1;
