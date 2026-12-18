package LocalHttpDemo;
use strict;
use warnings;
use File::Basename qw(dirname);
use File::Spec;
use Cwd qw(abs_path);
use Plugins;
use Log qw(message warning);

my $child;
my $dir = dirname(abs_path(__FILE__));
Plugins::register('LocalHttpDemo', 'Local-only HTTP demonstration', \&unload);

sub unload {
    if ($child) {
        eval { my $code; if ($child->GetExitCode($code) && $code == 259) { $child->Kill(0); } };
        $child = undef;
    }
    message "[LocalHttpDemo] Gerenciador encerrado.\n";
}

sub start_demo {
    if ($^O ne 'MSWin32') {
        warning "[LocalHttpDemo] Gerenciador destinado a Windows.\n";
        return;
    }
    unless (eval { require Win32; require Win32::Process; 1 }) {
        warning "[LocalHttpDemo] Win32::Process indisponivel; teste nao iniciado.\n";
        return;
    }
    my $perl = abs_path($^X);
    my $worker = File::Spec->catfile($dir, 'local_demo_worker.txt');
    unless (defined $perl && -f $worker) {
        warning "[LocalHttpDemo] Perl ou auxiliar nao encontrado.\n";
        return;
    }
    my $parent = Win32::GetCurrentProcessId();
    # Paths are quoted for Windows CreateProcess; no shell is involved.
    my $cmd = qq{"$perl" "$worker" $parent};
    my $ok = eval { Win32::Process::Create($child, $perl, $cmd, 0,
        Win32::Process::CREATE_NO_WINDOW(), $dir) };
    if ($ok) {
        message "[LocalHttpDemo] Auxiliar local iniciado, PID " . $child->GetProcessID() . ".\n";
        message "[LocalHttpDemo] Log: $dir/local_demo.log\n";
    } else {
        $child = undef;
        warning "[LocalHttpDemo] Nao foi possivel iniciar o auxiliar local.\n";
    }
}
start_demo();
1;
