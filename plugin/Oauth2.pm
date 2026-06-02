package Plugins::YouTube::Oauth2;

use strict;

use Data::Dumper;

use Slim::Utils::Prefs;
use Slim::Utils::Log;
use Slim::Utils::Cache;
use Slim::Utils::Strings qw(string cstring);
use JSON::XS::VersionOneAndTwo;

my $log   = logger('plugin.youtube');
my $prefs = preferences('plugin.youtube');
my $cache = Slim::Utils::Cache->new();

# coalesce concurrent refresh requests. without this, every caller
# fires its own POST and the responses race to overwrite refresh_token
# in prefs, which can prematurely invalidate the live token.
my @pendingCbs;
my $refreshInFlight = 0;

sub getToken {
	my $cb  = shift;
	my @params = @_;

	# queue this caller and only kick off the actual request once
	push @pendingCbs, [ $cb, \@params ];
	return if $refreshInFlight;
	$refreshInFlight = 1;

	my $post = 	"client_id=" . $prefs->get('client_id') .
				"&client_secret=" . $prefs->get('client_secret');

	my 	$code = $cache->get('yt:device_code');

	if (defined $code) {
		$post .= "&code=$code" .
				 "&grant_type=http://oauth.net/grant_type/device/1.0";
	} else {
		$post .= "&refresh_token=" . $prefs->get('refresh_token') .
				 "&grant_type=refresh_token";
	}

	my $drain = sub {
		$refreshInFlight = 0;
		my @cbs = @pendingCbs;
		@pendingCbs = ();
		for my $entry (@cbs) {
			my ($pcb, $pparams) = @$entry;
			eval { $pcb->(@$pparams) if $pcb; };
			$log->error("oauth cb die: $@") if $@;
		}
	};

	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $response = shift;
			my $result = eval { from_json($response->content) };

			if ($@) {
				$log->error(Data::Dump::dump($response)) unless main::DEBUGLOG && $log->is_debug;
				$log->error($@);
				$drain->();
			} else {
				$cache->set("yt:access_token", $result->{access_token}, $result->{expires_in} - 60);
				$prefs->set('refresh_token', $result->{refresh_token}) if $result->{refresh_token};

				$cache->remove('yt:user_code');
				$cache->remove('yt:verification_url');
				$cache->remove('yt:device_code');

				# response content holds the bearer + refresh tokens.
				# never log it raw, even at debug.
				$log->debug("token refresh ok") if main::DEBUGLOG;

				$drain->();
			}
		},
		sub {
			my ($self, $err, $resp) = @_;
			my $body = eval { $resp && $resp->content };
			my $parsed = $body ? eval { from_json($body) } : undef;
			my $oerr = ref($parsed) eq 'HASH' ? $parsed->{error} : '';

			$log->error("oauth refresh failed: $err" . ($oerr ? " ($oerr)" : ''));

			# invalid_grant = google revoked or expired the refresh_token.
			# drop it so we stop hammering, user has to re-auth.
			if ($oerr eq 'invalid_grant') {
				$prefs->remove('refresh_token');
				$cache->remove('yt:access_token');
				$log->warn('refresh_token dead, cleared. re-auth via plugin settings');
			}

			$drain->();
		},
		{
			timeout => 15,
		}
	);

	$http->post(
		"https://oauth2.googleapis.com/token",
		'Content-Type' => 'application/x-www-form-urlencoded',
		$post,
	);
}


sub getCode {
	my $post =	"client_id=" . $prefs->get('client_id') .
				"&scope=https://www.googleapis.com/auth/youtube.readonly";	
	
	$cache->remove('yt:user_code');
	$cache->remove('yt:verification_url');
	$cache->remove('yt:device_code');
	$cache->remove('yt:access_token');
						
	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub { 
			my $response = shift;
			my $result = eval { from_json($response->content) };
						
			if ($@) {
				$log->error(Data::Dump::dump($response)) unless main::DEBUGLOG && $log->is_debug;
				$log->error($@);
			} else {
				$cache->set("yt:device_code", $result->{device_code}, $result->{expires_in});
				$cache->set("yt:verification_url", $result->{verification_url}, $result->{expires_in});
				$cache->set("yt:user_code", $result->{user_code}, $result->{expires_in});

				# device code response is sensitive too.
				$log->debug("device code ok") if main::DEBUGLOG;
			}
		},
		sub { 
			$log->error($_[1]);
		},
		{
			timeout => 15,
		}
	);
	
	$http->post(
		"https://oauth2.googleapis.com/device/code",
		'Content-Type' => 'application/x-www-form-urlencoded',
		$post,
	);
}


1;
