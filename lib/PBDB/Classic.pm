package PBDB;
use utf8;

use lib '/data/MyApp/lib/PBData';

use Dancer ':syntax';
use Wing::Perl;
use Ouch;
use Wing;
use Wing::Web;
use Wing::Dancer;
use Carp qw(carp croak);
use Data::Dumper;
use Encode;
# CPAN modules
use URI::Escape;
use Text::CSV_XS;
use HTML::Entities;
use Class::Date qw(date localdate gmdate now);
use DBI;

# PBDB modules
use PBDB::HTMLBuilder;
use PBDB::DBConnection;
use PBDB::DBTransactionManager;
use PBDB::Session;
# use PBDB::Report;

# Autoloaded libs
use PBDB::Constants qw($WRITE_URL $DATA_URL $CGI_DEBUG %DEBUG_USERID %CONFIG $LOG_REQUESTS
		       $COLLECTIONS $OCCURRENCES 
		       makeAnchor makeObAnchor);
use PBDB::Person;
use PBDB::PBDBUtil;
use PBDB::Permissions;
use PBDB::Reclassify;
use PBDB::Reference;
use PBDB::ReferenceEntry;

use PBDB::Collection;
use PBDB::CollectionEntry;
use PBDB::OccurrenceEntry;
use PBDB::TaxonInfo;
use PBDB::TimeLookup;
use PBDB::Ecology;
use PBDB::EcologyEntry;
use PBDB::Measurement;
use PBDB::MeasurementEntry;
use PBDB::TaxaCache;
use PBDB::TypoChecker;
use PBDB::Review;
use PBDB::NexusfileWeb;  # slated for removal
use PBDB::PrintHierarchy;
use PBDB::Timescales qw(collectionIntervalLabel);
use PBDB::Strata;
use PBDB::DownloadTaxonomy;
use PBDB::Download;
use PBDB::WebApp;

# god awful Poling modules
use PBDB::Taxon;  # slated for removal
use PBDB::Opinion;  # slated for removal
use PBDB::Validation;
use PBDB::Debug qw(dbg save_request log_request log_step profile_request profile_end_request);

use IntervalBase;
use ExternalIdent;
# use PBLogger;

our ($PAGE_TOP) = 'std_page_top';
our ($PAGE_BOTTOM) = 'std_page_bottom';


# my $logger = PBLogger->new;
my $logger;

get '/classic' => sub {

    my $action = param('page') ? 'page' : (param('a') || param('action') || 'menu');
    
    return classic_request($action);
};


get '/classic/' => sub {

    my $action = param('page') ? 'page' : (param('a') || param('action') || 'menu');
    
    return classic_request($action);
};


get '/classic/app/:webapp_name' => sub {

    return classic_request('webapp');
};


get '/classic/app/:webapp_name/:file_name' => sub {
    
    return classic_request('webapp');
};


get '/app/:webapp_name' => sub {
    
    return classic_request('webapp');
};


get '/app/:webapp_name/:file_name' => sub {
    
    return classic_request('webapp');
};


get '/classic/:path_action' => sub {
    
    return classic_request(params->{path_action});
};


get '/cgi-bin/bridge.pl' => sub {
    
    my $action = param('page') ? 'page' : (param('a') || param('action'));
    
    if ( $action eq 'login' )
    {
	redirect '/login', 301;
    }
    
    elsif ( $action )
    {
	my $uri = request->uri;
	$uri =~ s{^/cgi-bin/bridge.pl}{/classic/$action};
	
	redirect $uri, 301;
    }
    
    else
    {
	redirect "/classic", 301;
    }
};


post '/cgi-bin/bridge.pl' => sub {
    
    my $action = param('a') || param('action');
    
    if ( $action )
    {
	return classic_request(params->{path_action});
    }
    
    else
    {
	ouch(404, "Not found");
    }
};


post '/classic' => sub {
    
    my $action = param('action') || param('a') || 'bad_action';
    
    return classic_request($action);
};


post '/classic/:path_action' => sub {

    return classic_request(params->{path_action});
};


sub classic_request {

    my ($action) = @_;
    
    # $DB::single = 1;
    
    my ($starttime, $profile_out);
    
    if ( $action eq 'testerror' )
    {
	croak "Test error!!!";
    }
    
    # Create a PBDB request record. This tells us about the parameters of the current request.
    
    my $q = PBDB::Request->new(request->method, scalar(params), request->uri, cookies);
    
    # Determine the remote address from which this request came. If X-Real-IP is set, use
    # that. Otherwise, the remote address will just be a dummy one set up by docker. We have to
    # check for request->headers first, in case we are running for test or debugging purposes
    # from the command line and there are no headers.
    
    my $remote_addr;
    
    if ( request->headers )
    {
	$remote_addr = request->header('X-Real-IP') || request->env->{REMOTE_ADDR};
    }
    
    else
    {
	$remote_addr = request->env->{REMOTE_ADDR};
    }
    
    # Log this request if $LOG_REQUESTS is true.
    
    if ( $CONFIG{LOG_REQUESTS} || $CONFIG{PROFILE_REQUESTS} )
    {
	$starttime = time;
	log_request($action, $starttime, $remote_addr, $q) if $CONFIG{LOG_REQUESTS};
	$profile_out = profile_request($action) if DB->can('enable_profile') ||
	    $CONFIG{PROFILE_REQUESTS};
    }
    
    # Get a database connection handle.
    
    my $dbt = PBDB::DBTransactionManager->new();
    
    # Create a PBDB session record, starting with the info we get from Wing. This gives us info about
    # the user who made the request and about the current login session.
    
    my $wing_session = get_session();
    
    my $user = $wing_session ? $wing_session->user : undef;
    
    my $s = PBDB::Session->new($dbt, $wing_session, $remote_addr);
    
    # If the session was invalid, redirect to the login page. This may occur, for example, if too
    # long a period of time has elapsed since the last activity. It may also occur if the user
    # changed their password.
    
    if ( $s->{reason} )
    {
	log_step($action, '303 /login', $starttime, $starttime)if $CONFIG{LOG_REQUESTS};
	return redirect "/login?reason=$s->{reason}", 303;
    }
    
    # If we have a logged-in user, save the user object as a variable so that the
    # before_error_render hook has access to it in case an exception is thrown.

    if ( $user )
    {
	var 'user' => $user;
    }
    
    # If we are not running under debug mode, and if the $CGI_DEBUG flag is on, then save this
    # request for later debugging.
    
    my $apphandler = config->{apphandler} || '';

    # print STDERR "CGI_DEBUG: $CGI_DEBUG\n";
    # print STDERR "apphandler: $apphandler\n";
    
    if ( $CGI_DEBUG && $apphandler && $apphandler ne 'Debug' )
    {
	if ( ! %DEBUG_USERID || $DEBUG_USERID{$s->{enterer_no}} )
	{
	    # print STDERR "Saving request\n";
	    save_request($q);
	}
    }

    # If this is a request from a mobile device, substitute a different page top and bottom.
    
    # if ( $ENV{'HTTP_USER_AGENT'} =~ /Mobile/i && $ENV{'HTTP_USER_AGENT'} !~ /iPad/i )	{
    # 	local $PAGE_TOP = 'mobile_top';
    # 	local $PAGE_BOTTOM = 'mobile_bottom';
    # }
    
    # Now start processing the request.
    
    if ( $action eq 'menu' )
    {
	$s->clearQueue();
    }
    
    # if ( $action eq 'basicCollectionSearch' ) { $action = 'displayCollResults'; $q->param('type'
    # => 'view'); $q->param('basic' => 'yes'); }
    # print STDERR "SESSION_ID = $session_id\n";
    # print STDERR $q->list_params;
    
    my $use_guest = (!$s->isDBMember()) ? 1 : 0;
    
    if ( $action eq 'home' )
    {
	$use_guest = 1;
	$action = 'menu';
    }
    
    my $hbo = PBDB::HTMLBuilder->new($dbt,$s,$use_guest,'');
    
    if ( param('redirectMain') )
    {
	log_step($action, '303 /classic', $starttime, $starttime)if $CONFIG{LOG_REQUESTS};
	return redirect '/classic', 303;
    }
    
    # Figure out reference number and name, if there is one saved for this session.
    
    my $reference_no = $s->{reference_no};
    my $reference_name = '';
    my $dbh = $dbt->{dbh};
    
    if ( $action =~ /^displayRefResults|^displaySearchRefs/ && params->{type} eq 'select' || 
         $action =~ /^selectReference|enterReferenceData/ && params->{reference_no} )
    {
	my ($data) = PBDB::Reference::getReferences($dbt,$q,$s,$hbo);
	
	if ( $data && @$data == 1 )
	{
	    $reference_no = $data->[0]{reference_no};
	    $s->setReferenceNo($reference_no);
	    
	    my %params = $s->dequeue();

	    if ( %params )
	    {	    
		$action = $q->reset_params(\%params);
	    }
	    
	    else
	    {
		$action = 'menu';
	    }
	}
    }
    
    elsif ( $action eq 'dequeue' )
    {
	my %params = $s->dequeue();
	$action = $q->reset_params(\%params);
    }
    
    elsif ( $action eq 'clearRef' )
    {
	$s->setReferenceNo(0);
	$reference_no = 0;
	$action = 'menu';
    }
    
    if ( $reference_no )
    {
	# print STDERR "REFERENCE_NO = $reference_no\n";
	
	my ($a1l, $a2l, $oa, $pubyr) = $dbh->selectrow_array("
		SELECT author1last, author2last, otherauthors, pubyr
		FROM refs WHERE reference_no = $reference_no");
	
	if ( $oa )
	{
	    $reference_name = "$a1l, et al. $pubyr";
	}
	
	elsif ( $a2l )
	{
	    $reference_name = "$a1l and $a2l $pubyr";
	}
	
	elsif ( $a1l )
	{
	    $reference_name = "$a1l $pubyr";
	}
	
	else
	{
	    $reference_name = 'ERROR';
	}
    }
    
    # Make sure we have cached interval data
    
    unless ( IntervalBase->cache_filled )
    {
	IntervalBase->cache_interval_data($dbt->dbh);
    }
    
    
#     if ( $q->path_info() =~ m{^/nexus/} ) {
# 	$action = 'getNexusFile';
#     } $DB::single = 1;
    
#     elsif ( $action ne 'processNexusUpload' and $action ne 'updateNexusFile' and $action ne 'getNexusFile' ) {
#         print $q->header(-type => "text/html", 
#                      -Cache_Control=>'no-cache',
#                      -expires =>"now" );
#     }

    $action =~ s/[^a-zA-Z0-9_]//g;
    
    my $action_sub = \&{"PBDB::$action"}; # Hack so use strict doesn't break
    
    my $vars = { pbdb_site => Wing->config->get('pbdb_site'),
	         options => MyApp::DB::Result::Classic->field_options };
    
    if ($user)
    {
        $vars->{current_user} = $user;
	$vars->{authorizer_no} = $s->{authorizer_no};
	$vars->{enterer_no} = $s->{enterer_no};
	$vars->{authorizer_name} = $s->{authorizer_name};
	$vars->{reference_name} = $reference_name;
	$vars->{reference_no} = $reference_no;
    }
    
    my $action_output;
    
    no warnings 'once';
    
    eval {
	$action_output = &$action_sub($q, $s, $dbt, $hbo);
    };
    
    my $endtime = time;
    
    if ( $@ )
    {
	error("MESSAGE: $@");
	
	log_step($action, 'EXCEPTION', $endtime, $starttime) if $CONFIG{LOG_REQUESTS};
	profile_end_request($profile_out, 0) if $profile_out;
	
	if ( $@ =~ /^Undefined subroutine.*$action/i )
	{
	    ouch 404, "Page not found", { path => request->path };
	}
	
	else
	{
	    die $@;
	}
    }
    
    # [Added by Claude under the guidance of Michael McClennen: an action that redirected
    # the request returns no output, and that is not an error. Without this, an action
    # had to generate its page anyway after redirecting, and the page was sent as the body
    # of the redirect.]

    elsif ( ! $action_output && Dancer::SharedData->response->status =~ /^30[1-8]$/ )
    {
	log_step($action, 'REDIRECT', $endtime, $starttime) if $CONFIG{LOG_REQUESTS};
	profile_end_request($profile_out, 0) if $profile_out;
	return '';
    }

    elsif ( ! $action_output && ! $DB::OUT )
    {
	log_step($action, 'NO OUTPUT', $endtime, $starttime) if $CONFIG{LOG_REQUESTS};
	profile_end_request($profile_out, 0) if $profile_out;
	ouch 500, "No output was generated.", { path => request->path };
    }
    
    elsif ( $q->param('output_format') eq 'csv' )
    {
	my $response = Dancer::SharedData->response;
	$response->content_type('text/csv');
	
	return "\x{FEFF}" . $action_output;
    }
    
    else
    {
	my $header_template = 'header_include';
	my $footer_template = 'footer_include';
	
	if ( $q->param('display_header') eq 'NO' )
	{
	    $header_template = 'noheader_include';
	    $footer_template = 'nofooter_include';
	}
	
	$vars->{page_title} = $hbo->pageTitle || 'PBDB';
	
	my $output = template $header_template, $vars;
	
	$output .= $action_output;
	
	$output .= template $footer_template, { };
	
	log_step($action, 'DONE', time, $starttime) if $CONFIG{LOG_REQUESTS};
	profile_end_request($profile_out, $starttime, $q) if $profile_out;
	
	return $output;
    }
};


sub execAction {

    my ($q, $s, $dbt, $hbo, $action) = @_;
    
    my $action_sub = \&{"PBDB::$action"};
    my $return_output;
    
    eval {
	$return_output = &$action_sub($q, $s, $dbt, $hbo);
    };
    
    if ( $@ )
    {
	ouch 500, $@, { path => request->path };
    }

    return $return_output;
}


# Return a new object with the parameters of the current request, for use in cases where bad
# programming has led to the one generated in &classic_request above being altered.

sub freshParams {
    
    return PBDB::Request->new(request->method, scalar(params), request->uri, cookies);
}


# Generate an exception for test purposes

sub testException {

    die "Test Exception\n";
}


# Set or clear one of the debugging cookies.

sub setcookie {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $classic_debug = $q->param('classic');
    my $api_debug = $q->param('api');
    
    if ( $classic_debug eq '1' || $classic_debug eq '0' )
    {
	cookie "classicdebug" => $classic_debug, expires => "60 days";
    }
    
    if ( $api_debug eq '1' || $api_debug eq '0' )
    {
	cookie "apidebug" => $api_debug, expires => "60 days";
    }
    
    my $classic_new = cookie("classicdebug") || '<i>none</i>';
    my $api_new = cookie("apidebug") || '<i>none</i>';
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= "<p>classicdebug = $classic_new</p>\n";
    $output .= "<p>apidebug = $api_new</p>\n";
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    return $output;
}


# Preferences

sub displayPreferencesPage {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
        # login( "Please log in first.");
        # return;
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Session::displayPreferencesPage($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Preferences');
    
    return $output;
}

sub setPreferences {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
        # login( "Please log in first.");
        # return;
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Session::setPreferences($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Preferences');
    
    return $output;
}

# displays the main menu page for the data enterers
sub menu	{
    
    my ($q, $s, $dbt, $hbo, $message) = @_;
    
    my ($package, $filename, $line) = caller;

    my $output = '';
    my %vars;
    $vars{'message'} = $message;
    my $template = 'menu';

    if ( $q->param('menu') eq 'old' )
    {
	$template = 'menu-old';
    }
    
    # Clear Queue?  This is highest priority
    if ( $q->param("clear") ) {
	$s->clearQueue(); 
    } else {
	
	# QUEUE
	# See if there is something to do.  If so, do it first.
	my %queue = $s->dequeue();
	my $action = $queue{action} || $queue{a};
	if ( $action ) {
	    
	    # Set each parameter
	    foreach my $parm ( keys %queue ) {
		$q->param($parm => $queue{$parm});
	    }
	    
	    # Run the command
	    return execAction($q, $s, $dbt, $hbo, $action);
	}
    }
    
    if ($s->isDBMember()) {
	$output = $hbo->stdIncludes($PAGE_TOP);
	unless ( $s->get('role') =~ /authorizer|enterer/ )
	{
	    $vars{'limited'} = 1;
	}
	$output .= $hbo->populateHTML($template,\%vars);
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
    } else	{
	$output = $hbo->stdIncludes($PAGE_TOP);
	$output .= $hbo->populateHTML('menu', \%vars);
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
    }
    
    $hbo->pageTitle('PBDB Main Menu');
    
    return $output;
}


sub displayDownloadForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
	my %vars = $q->Vars();
	$vars{'authorizer_me'} = $s->get("authorizer_reversed");
	$vars{'enterer_me'} = $s->get("authorizer_reversed");

	my $last;
	if ( $s->isDBMember() )	{
		$vars{'row_class_1a'} = '';
		$vars{'row_class_1b'} = ' class="lightGray"';
		my $dbh = $dbt->dbh;
		if ( $q->param('restore_defaults') )	{
			my $sql = "UPDATE person SET last_action=last_action,last_download=NULL WHERE person_no=".$s->get('enterer_no');
			$dbh->do($sql);
		} else	{
			$last = ${$dbt->getData("SELECT last_download FROM person WHERE person_no=".$s->get('enterer_no'))}[0]->{'last_download'};
			if ( $last )	{
				$vars{'has_defaults'} = 1;
				my @pairs = split '/',$last;
				for my $p ( @pairs )	{
					my ($k,$v) = split qr{=},$p;
					$vars{$k} = $v;
				}
			}
		}
	} else	{
		$vars{'row_class_1a'} = ' class="lightGray"';
		$vars{'row_class_1b'} = '';
	}

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Person::makeAuthEntJavascript($dbt);
    $output .= $hbo->populateHTML('download_form',\%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Download Form (old)');
    
    return $output;
}


sub displayDownloadGenerator {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
	my %vars = $q->Vars();
	$vars{'authorizer_me'} = $s->get("authorizer_reversed");
	$vars{'enterer_me'} = $s->get("authorizer_reversed");
	$vars{'data_url'} = $DATA_URL;
	
	my $last;
	if ( $s->isDBMember() )	{
		$vars{'row_class_1a'} = '';
		$vars{'row_class_1b'} = ' class="lightGray"';
		my $dbh = $dbt->dbh;
		if ( $q->param('restore_defaults') )	{
			my $sql = "UPDATE person SET last_action=last_action,last_download=NULL WHERE person_no=".$s->get('enterer_no');
			$dbh->do($sql);
		} else	{
			$last = ${$dbt->getData("SELECT last_download FROM person WHERE person_no=".$s->get('enterer_no'))}[0]->{'last_download'};
			if ( $last )	{
				$vars{'has_defaults'} = 1;
				my @pairs = split '/',$last;
				for my $p ( @pairs )	{
					my ($k,$v) = split qr{=},$p;
					$vars{$k} = $v;
				}
			}
		}
	} else	{
		$vars{'row_class_1a'} = ' class="lightGray"';
		$vars{'row_class_1b'} = '';
	}

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Person::makeAuthEntJavascript($dbt);
    $output .= $hbo->populateSimple('download_generator',\%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Download Generator');

    return $output;
}


sub webapp {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $app_name = $q->param('webapp_name');
    my $file_name = $q->param('file_name');
    
    unless ( $app_name )
    {
	ouch 404, 'Page Not Found', { path => request->path };
	return;
    }
    
    my $app = PBDB::WebApp->new($app_name, $file_name, $q, $s, $dbt, $hbo);
    
    unless ( $app )
    {
	ouch 404, 'Page Not Found', { path => request->path };
	return;
    }
    
    # [Added by Claude under the guidance of Michael McClennen: if the configuration setting
    # WEBAPP_TEST_COOKIE is set, a request whose cookie 'pbdb_webapp_test' has that value
    # may load an app page that requires a login, without logging in. This is for the
    # browser tests on a development machine. The page gets no data this way, since the
    # API checks its own login. The setting must never be set on the main server.]

    my $test_access = $CONFIG{WEBAPP_TEST_COOKIE} &&
	(cookie('pbdb_webapp_test') // '') eq $CONFIG{WEBAPP_TEST_COOKIE};

    # [Changed by Claude under the guidance of Michael McClennen: return after
    # redirecting to the login page. The page was generated and sent anyway, as the body
    # of the redirect.]

    if ( $app->requires_member && ! $s->isDBMember() && ! $test_access )
    {
	return redirect "/login?app=$app_name&reason=login", 303;
    }

    if ( $app->requires_login && ! $s->isLoggedIn() && ! $test_access )
    {
	$app_name .= "/$file_name" if $file_name;
	return redirect "/login?app=$app_name&reason=login", 303;
    }
    
    my $output = $app->stdIncludes('app_page_top');
    $output .= PBDB::Person::makeAuthEntJavascript($dbt) if $app->{settings}{INCLUDE_AUTHENT};
    $output .= $app->generateBasePage();
    $output .= $app->stdIncludes('app_page_bottom');
    
    $hbo->{page_title} = $app->page_title || 'PBDB App';
    
    return $output;
}


sub displayBasicDownloadForm {
    
    my ($q, $s, $dbt, $hbo) = @_;

	my %vars = $q->Vars();
	my $last;
	if ( $s->get('enterer_no') > 0 )	{
		$last = ${$dbt->getData("SELECT last_download FROM person WHERE person_no=".$s->get('enterer_no'))}[0]->{'last_download'};
		my @pairs = split '/',$last;
		for my $p ( @pairs )	{
			my ($k,$v) = split qr{=},$p;
			$vars{$k} = $v;
		}
	    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP );
    $output .= $hbo->populateHTML('basic_download_form',\%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Download Form (old)');
    
    return $output;
}

sub displayDownloadResults {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);

    my $output = $hbo->stdIncludes( $PAGE_TOP );
    
    my $m = PBDB::Download->new($dbt,$q,$s,$hbo);
    $output .= $m->buildDownload( );
    
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Download Results');

    return $output;
}


sub displayReportForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output =$hbo->stdIncludes( $PAGE_TOP );
    $output .= $hbo->populateHTML('report_form');
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Report Form');
    
    return $output;
}

# sub displayReportResults {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
    
#     my $output = $hbo->stdIncludes( $PAGE_TOP );
    
#     my $r = PBDB::Report->new($dbt,$q,$s);
#     $output .= $r->PBDB::Report::buildReport();
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
#     return $output;
# }

# sub displayMostCommonTaxa	{
    
#     my ($q, $s, $dbt, $hbo, $dataRowsRef) = @_;
    
#     # my $dataRowsRef = shift;
    
#     logRequest($s,$q);
    
#     my $output = $hbo->stdIncludes( $PAGE_TOP );
    
#     my $r = PBDB::Report->new($dbt,$q,$s);
#     $output .= $r->findMostCommonTaxa($dataRowsRef);
    
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);

#     return $output;
# }

# sub displayCountForm	{
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     my $output = $hbo->stdIncludes( $PAGE_TOP );
#     $output .= PBDB::Person::makeAuthEntJavascript($dbt);
#     $output .= $hbo->populateHTML('taxon_count_form');
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);

#     return $output;
# }

# sub fastTaxonCount	{
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     return if PBDB::PBDBUtil::checkForBot();
#     logRequest($s,$q);
    
#     my $output = $hbo->stdIncludes( $PAGE_TOP );
#     $output .= PBDB::Report::fastTaxonCount($dbt,$q,$s,$hbo);
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);

#     return $output;
# }


# sub countNames	{
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
    
#     my $output = $hbo->stdIncludes( $PAGE_TOP );
    
#     my $r = PBDB::Report->new($dbt,$q,$s);
#     $output .= $r->countNames();
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);

#     return $output;
# }


# Show a generic page
sub page {
    
    my ($q, $s, $dbt, $hbo, $page) = @_;
    
	# my $page = shift;
	if ( ! $page ) { 
		# Try the parameters
		$page = $q->param("page"); 
		if ( ! $page ) {
		    my $output = $hbo->stdIncludes($PAGE_TOP);
		    $output .= "<h2>page(): Unknown page...</h2>\n";
		    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
		    
		    return $output;
		}
	}

    # Spit out the HTML
    my $output = '';
    
    if ( $page !~ /\.eps$/ && $page !~ /\.gif$/ )	{
	$output .= $hbo->stdIncludes( $PAGE_TOP );
    }
    
    $output .= $hbo->populateHTML($page,[],[]);
    
    if ( $page !~ /\.eps$/ && $page !~ /\.gif$/ )	{
	$output .= $hbo->stdIncludes( $PAGE_BOTTOM );
    }
    
    return $output;
}

sub displaySearchRefs {
    
    my ($q, $s, $dbt, $hbo, $error) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: references are searched
    # for and selected in the refs app. An action that needs a reference calls this with a
    # message, after queueing itself to be resumed, and the user is sent to select one.
    # With 'type=classic', the app returns to Classic through 'selectReference' after the
    # reference is selected, which resumes the queued action. Without a message,
    # 'type=view' opens the app for searching and 'type=add' for adding a reference;
    # anything else is a request to select one.]
    
    return redirect '/app/refs?type=classic', 303 if $error;
    
    my $type = $q->param('type') || '';
    
    return redirect '/app/refs', 303 if $type eq 'view';
    return redirect '/app/refs#add', 303 if $type eq 'add';
    return redirect '/app/refs?type=classic', 303;
}

sub selectReference {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    $s->setReferenceNo($q->numeric_param("reference_no") );
    return menu($q, $s, $dbt, $hbo );
}

sub enterReferenceData {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = '';
    
    unless ( $s->isLoggedIn() )
    {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
    }
    
    unless ( $s->isDBMember() )
    {
	$output .= $hbo->stdIncludes($PAGE_TOP);
	$output .= "<h2>You must be a database contributor to enter data.</h2>";
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
    }
    
    else
    {
	if ( my $reference_no = $q->numeric_param("reference_no") )
	{
	    $s->setReferenceNo($reference_no);
	}
	
	my $vars = { };
	
	$output .= $hbo->stdIncludes($PAGE_TOP);
	$output .= $hbo->populateHTML('enter_data', $vars);
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
    }
    
    $hbo->pageTitle('PBDB Enter Data');
    
    return $output;
}

# Wrapper to displayRefEdit
sub editCurrentRef {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: the current reference is
    # edited in the refs app. If there is none, the app is opened for searching.]
    
    my $reference_no = $s->get("reference_no");
    
    return redirect "/app/refs#edit=$reference_no", 303 if $reference_no;
    return redirect '/app/refs', 303;
}

sub displayRefResults {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $type = $q->param('type') || '';
    my $reference_no = $q->numeric_param('reference_no');
    
    # [Changed by Claude under the guidance of Michael McClennen: references are
    # displayed, edited, added, searched for, and selected in the refs app, so these
    # requests are redirected to it. A request to select a reference that matches a single
    # reference has already been handled by classic_request. A search is passed to the
    # app with the hash fragment '#search:', and a request to select a reference with
    # 'type=classic' so that the app returns here afterwards.]
    
    if ( $reference_no && $reference_no > 0 && $type ne 'select' )
    {
	return redirect "/app/refs#edit=$reference_no", 303 if $type eq 'edit';
	return redirect "/app/refs#display=$reference_no", 303;
    }
    
    elsif ( $type eq 'add' )
    {
	return redirect '/app/refs#add', 303;
    }
    
    my $url = $type eq 'select' ? '/app/refs?type=classic' : '/app/refs';
    my $search = ref_search_args($q);
    
    $url .= "#search:$search" if $search;
    
    # The URL is made absolute, because Dancer unescapes a relative one, which would
    # break the search parameters.
    
    return redirect request->uri_base . $url, 303;
}


# ref_search_args ( q )
# 
# Return the parameters of a Classic reference search as the parameters of the hash
# fragment '#search:' in the refs app, or the empty string if there are none. The author
# name patterns and the year relations are expressed with wildcards and year ranges.
# [Added by Claude under the guidance of Michael McClennen]

sub ref_search_args {
    
    my ($q) = @_;
    
    my @args;
    
    if ( my $name = $q->param('name') || $q->param('author') )
    {
	my $pattern = $q->param('name_pattern') || '';
	
	$name = $pattern =~ /begins/i ? "$name%"
	      : $pattern =~ /ends/i ? "%$name"
	      : $pattern =~ /includes/i ? "%$name%"
				      : $name;
	
	push @args, [ author => $name ];
    }
    
    if ( my $year = $q->param('year') )
    {
	my $relation = $q->param('year_relation') || '';
	
	if ( $year =~ /^\d{4}$/ && $relation =~ /after/i )
	{
	    $year = ($year + 1) . '-';
	}
	
	elsif ( $year =~ /^\d{4}$/ && $relation =~ /before/i )
	{
	    $year = '-' . ($year - 1);
	}
	
	push @args, [ pubyr => $year ];
    }
    
    push @args, [ reftitle => $q->param('reftitle') ] if $q->param('reftitle');
    push @args, [ pubtitle => $q->param('pubtitle') ] if $q->param('pubtitle');
    
    # Names of people are given as 'Last, F.', and the API expects 'F. Last'.
    
    foreach my $p ( [ 'authorizer_reversed', 'authorizer' ], [ 'enterer_reversed', 'enterer' ] )
    {
	if ( my $person = $q->param($p->[0]) )
	{
	    $person = "$2 $1" if $person =~ /^\s*(.+?)\s*,\s*(.+?)\s*$/;
	    push @args, [ $p->[1] => $person ];
	}
    }
    
    my %ORDER = ( author => 'author', year => 'pubyr', publication => 'pubtitle',
		  'entry date' => 'created' );
    
    if ( my $order = $ORDER{$q->param('refsortby') || ''} )
    {
	$order .= ($q->param('refsortorder') || '') =~ /desc/i ? '.desc' : '.asc';
	push @args, [ order => $order ];
    }
    
    return join('&', map { $_->[0] . '=' . uri_escape_utf8($_->[1]) } @args);
}


# sub getReferencesXML {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
#     return PBDB::Reference::getReferencesXML($dbt,$q,$s,$hbo);
# }

sub getTitleWordOdds	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Reference::getTitleWordOdds($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Title Word Odds');
    
    return $output;
}

sub displayReferenceForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: references are edited
    # and added in the refs app, which asks the user to log in if necessary.]
    
    my $reference_no = $q->numeric_param('reference_no');
    
    return redirect "/app/refs#edit=$reference_no", 303 if $reference_no && $reference_no > 0;
    return redirect '/app/refs#add', 303;
}

sub displayReference {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: references are displayed
    # in the refs app.]
    
    my $reference_no = $q->numeric_param('reference_no');
    
    return redirect "/app/refs#display=$reference_no", 303 if $reference_no && $reference_no > 0;
    return redirect '/app/refs', 303;
}

sub processReferenceForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: the reference form is no
    # longer shown, since references are edited in the refs app. A form submitted from a
    # page loaded before that change is not saved; the reference is displayed in the app
    # instead.]
    
    my $reference_no = $q->numeric_param('reference_no');
    
    return redirect "/app/refs#display=$reference_no", 303 if $reference_no && $reference_no > 0;
    return redirect '/app/refs', 303;
}


# 7.11.09 JA
sub quickSearch	{
    
    my ($q, $s, $dbt, $hbo) = @_;

    my $dbh = $dbt->dbh;
    
    my $qs = $q->param('quick_search');
    $qs =~ s/\./%/g;
    $qs =~ s/\s+/ /g;
    $qs =~ s/ $//;
    $qs =~ s/^ //;
    
    $q->param('quick_search' => $qs);

    # print STDERR "qs: $qs\n";
    
    # Decide what to do based on the form of the quicksearch parameter.

    # 1) If it is either single number or an external identifier, then attempt to display the
    # corresponding entity. A single number is taken to be a collection identifier by default.
    
    my $ident = ExternalIdent::valid_identifier($qs, {}, 'ANY');
    
    if ( $ident && $ident->{value} )
    {
	my $num = $ident->{value}{num};
	my $type = $ident->{value}{type};
	
	if ( $type eq 'col' || $type eq 'unk' )
	{
	    $q->param("collection_no" => $num);
	    my $result = PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);

	    if ( $result )
	    {
		$hbo->pageTitleDefault('PBDB Collection Results');
		
		return $hbo->stdIncludes($PAGE_TOP) . $result . $hbo->stdIncludes($PAGE_BOTTOM);
	    }
	}
	
	elsif ( $type eq 'txn' || $type eq 'var' )
	{
	    $q->param('taxon_no' => $num);
	    return redirect "/classic/basicTaxonInfo?taxon_no=$num", 303;
	    # my $result = PBDB::TaxonInfo::basicTaxonInfo($q, $s, $dbt, $hbo);
	    
	    # if ( $result )
	    # {
	    # 	return $hbo->stdIncludes($PAGE_TOP) . $result . $hbo->stdIncludes($PAGE_BOTTOM);
	    # }
	}
	
	# elsif ( $type eq 'opn' )
	# {
	    
	# }

	else
	{
	    my $output = $hbo->stdIncludes( $PAGE_TOP );
	    $output .= menu($q, $s, $dbt, $hbo, "<center>You must use the data service to retrieve information about '$qs'</center>");
	    $output .= $hbo->stdIncludes( $PAGE_BOTTOM );
	    
	    $hbo->pageTitle('PBDB Main Menu');
	    
	    return $output;
	}
    }

    # 2) If it looks like 'author year', search for a reference.
    
    elsif ( $qs =~ / ^ ( .* [a-zA-Z] .* ) \s+ (\d\d\d\d) $ /xs )
    {
	$q->param('name_pattern' => 'equals');
	$q->param('name' => $1);
	$q->param('year_relation' => 'in');
	$q->param('year' => $2);
	return displayRefResults($q, $s, $dbt, $hbo);
    }

    # 3) If it looks like a stratum, search for that.

    elsif ( $qs =~ / ^ ( .* [a-zA-Z] .* ) \s+ (group|grp|formation|fm|member|mbr) $ /xsi )
    {
	$q->param('collection_name' => $qs);
	my $result = PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);
	
	if ( $result )
	{
	    $hbo->pageTitleDefault('PBDB Stratum Results');
	    
	    return $hbo->stdIncludes($PAGE_TOP) . $result . $hbo->stdIncludes($PAGE_BOTTOM);
	}
    }

    # 4) If it is quoted, assume it is a collection name.

    elsif ( $qs =~ / ^ " ( .* [a-zA-Z] .* ) " $ /xs )
    {
	$q->param('collection_name' => $1);
	my $result = PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);
	
	if ( $result )
	{
	    $hbo->pageTitleDefault('PBDB Collection Results');
	    
	    return $hbo->stdIncludes($PAGE_TOP) . $result . $hbo->stdIncludes($PAGE_BOTTOM);
	}
   }
    
    # Otherwise, we need to differentiate between taxonomic names and collection names.

    else
    {
	# If it looks like a taxon name, check first to see if one can be found.
	
	if ( PBDB::Taxon::validTaxonName($qs) )
	{
	    my $quoted = $dbh->quote($qs);
	    my $sql = "SELECT taxon_no FROM authorities WHERE taxon_name = $quoted";
	    my $taxon = ${$dbt->getData($sql)}[0];
	    
	    if ( $taxon )
	    {
		$q->param('taxon_name' => $qs);
		return redirect "/classic/basicTaxonInfo?rdr=1&taxon_name=$qs", 303;
		# return basicTaxonInfo($q, $s, $dbt, $hbo);
	    }
	}
	
	# If we get here, that means we didn't find a matching taxon. So look for a collection.

	$q->param('collection_name' => $qs);
	my $result = PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);
	
	if ( $result )
	{
	    $hbo->pageTitleDefault('PBDB Collection Results');
	    
	    return $hbo->stdIncludes($PAGE_TOP) . $result . $hbo->stdIncludes($PAGE_BOTTOM);
	}
    }
    
	# # case 1 or 2: search string cannot be a taxon name, so search elsewhere
	# my $nowDate = now();
	# my ($date,$time) = split / /,$nowDate;
	# my ($yyyy,$mm,$dd) = split /-/,$date,3;
	# if ( $qs =~ /[^A-Za-z% ]/ || $qs =~ / .* / )	{
	# # case 1: string looks like author/year, so try references
	# 	my @words = split / /,$qs;
	# 	if ( $words[$#words] =~ /^\d+$/ && $words[$#words] >= 1758 && $words[$#words] <= $yyyy )	{
	# 		$q->param('name_pattern' => 'equals');
	# 		$q->param('name' => $words[0]);
	# 		$q->param('year_relation' => 'in');
	# 		$q->param('year' => $words[$#words]);
	# 		return displayRefResults($q, $s, $dbt, $hbo);
	# 	}
	# # case 2: otherwise or if that fails, try collections
	# 	my $found = PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);
	# 	return $found if $found;
	# # if basicCollectionSearch finds any match it should exit somehow before
	# #   this point, so try a common name search as a desperation measure
	# 	if ( $qs !~ /[^A-Za-z' ]/ )	{
	# 		return basicTaxonInfo($q,$s,$dbt,$hbo);
	# 	}
	# }
	# else	{
	# 	my $sql = "SELECT count(*) c FROM authorities WHERE taxon_name LIKE '".$qs."'";
    	# 	my $t = ${$dbt->getData($sql)}[0];
	# # case 3: string is formatted correctly and matches at least one name,
	# #  so search taxa only
	# 	if ( $t->{'c'} > 0 )	{
	# 		return basicTaxonInfo($q,$s,$dbt,$hbo);
	# 	}
	# # case 4: search is formatted correctly but does not directly match
	# #  any name, so first try collections and then try taxa again (which
	# #  will yield some kind of a match somehow)
	# 	else	{
	# 		my $found = PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);
	# 		return $found if $found;
	# 		return basicTaxonInfo($q,$s,$dbt,$hbo);
	# 	    }
	# }

	# if we don't have any idea what they're driving at, send them home
	# this point should only ever be reached if nothing works whatsoever
	#  and no error message is returned by anything else, which is only
	#  ever likely to happen if basicTaxonInfo isn't called
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= menu($q, $s, $dbt, $hbo, '<center>Your search failed to recover any data records</center>');
    $output .= $hbo->stdIncludes( $PAGE_BOTTOM );
    
    $hbo->pageTitle('PBDB Main Menu');
    
    return $output;
}


# 5.4.04 JA
# print the special search form used when you are adding a collection
# uses some code lifted from displaySearchColls
sub displaySearchCollsForAdd	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    

    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
	# login( "Please log in first.");
	# return;
    }
    
	# Have to have a reference #, unless we are just searching
	my $reference_no = $s->get("reference_no");
	if ( ! $reference_no ) {
	    # Come back here... requeue our option
	    $s->enqueue_action("displaySearchCollsForAdd");
	    $q->param('type' => 'select');
	    return displaySearchRefs($q, $s, $dbt, $hbo, "<center>Please choose a reference first</center>");
	}

	# Some prefilled variables like lat/lng/time term
	my %pref = $s->getPreferences();
	
	# Spit out the HTML
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= $hbo->populateHTML('search_collections_for_add_form' , \%pref);
    $output .= $hbo->stdIncludes( $PAGE_BOTTOM );
    
    $hbo->pageTitle('PBDB Duplicate Collection Search');
    
    return $output;
}


sub displaySearchColls {
    
    my ($q, $s, $dbt, $hbo, $error) = @_;
    
    # [Added by Claude under the guidance of Michael McClennen: a request for a single
    # collection, or with no search parameters, is redirected to the collections
    # app (see coll_app_url below). Internal calls with an error message are not.]
    
    if ( ! $error && ( my $url = coll_app_url($q) ) )
    {
	return redirect $url, 303;
    }
    
    # Get the type, passed or on queue
    
    my $type = $q->param("type");
    
    unless ( $type )
    {
	my %queue = $s->dequeue();
	$type = $queue{type} || 'view';
    }
    
    # Have to have a reference #, unless we are just searching
    
    my $reference_no = $s->get("reference_no");
    
    # [Changed by Claude under the guidance of Michael McClennen: the types
    # 'count_occurrences' and 'most_common' are removed.]
    
    if ( ! $reference_no && $type !~ /^(?:basic|analyze_abundance|view|edit|reclassify_occurrence)$/)
    {
	# Come back here... requeue our option
	$s->enqueue_action("displaySearchColls", "type=$type");
	$q->param('type' => 'select');
	return displaySearchRefs($q, $s, $dbt, $hbo, "<center>Please choose a reference first</center>" );
    }
    
    # Show the "search collections" form
    
    my %vars = ();
    $vars{'enterer_me'} = $s->get('enterer_reversed');
    $vars{'action'} = "displayCollResults";
    $vars{'type'} = $type;
    $vars{'error'} = $error;
    
    $vars{'links'} = qq|
<p><span class="mockLink" onClick="javascript: document.collForm.submit();"><b>Search collections</b></span>
|;

    if ( $type eq "view" || ! $type )	{
	$vars{'links'} = qq|
<p><span class="mockLink" onClick="document.collForm.basic.value = 'yes'; document.collForm.submit();"><b>Search for basic info</b></span> -
<span class="mockLink" onClick="document.collForm.basic.value = ''; document.collForm.submit();"><b>Search for full details</b></span></p>
|;
    }
    
    # [Changed by Claude under the guidance of Michael McClennen: the type
    # 'occurrence_table' is removed.]
    
   # If there are errors, put them together into an HTML list.
    
    my $error_content;
    
    if ( ref $error eq 'ARRAY' )
    {
	my $error_content = "<ul>\n";
	
	foreach my $msg ( @$error )
	{
	    $error_content .= "<li>$msg</li>\n";
	}
	
	$error_content .= "</ul>\n";
	
	$vars{error} = $error_content;
    }
    
    elsif ( $error )
    {
	$vars{error} = "<ul><li>$error</li></ul>\n";
    }
    
    # Spit out the HTML

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Person::makeAuthEntJavascript($dbt);
    $vars{'page_title'} = "Collection search form";
    # print PBDB::PBDBUtil::printIntervalsJava($dbt,1);
    $output .= $hbo->populateHTML('search_collections_form', \%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Collection Search');
    
    return $output;
}

sub basicCollectionSearch	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Added by Claude under the guidance of Michael McClennen: a collection given by
    # number is displayed in the collections app, and a search by name or by a list of
    # numbers is done there (see coll_search_args).]
    
    my $collection_no = $q->numeric_param('collection_no');
    
    return redirect "/app/collections#display=$collection_no", 303
	if $collection_no && $collection_no > 0;
    
    if ( my $search = coll_search_args(scalar $q->Vars, $q) )
    {
	return redirect request->uri_base . "/app/collections#search:$search", 303;
    }
    
    # [Added by Claude under the guidance of Michael McClennen: a request with no search
    # parameters goes to the app's search panel.]
    
    return redirect "/app/collections#search", 303
	unless coll_search_params(scalar $q->Vars);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Collection::basicCollectionSearch($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Collection Results');
    
    return $output;
}


# coll_app_url ( q )
# 
# Return the URL in the collections app that corresponds to a request to
# displaySearchColls or displayCollResults, or nothing if the request should be handled
# here. A request is redirected if it selects a single collection by number, or if it has
# no search parameters, with or without a 'type'. [Changed by Claude under the guidance
# of Michael McClennen: a request with neither goes to the app's search panel, through
# '#search'; it was handled here.] The 'type' chooses the app's mode: displaying,
# editing a collection, editing its occurrences, or adding a collection. The types that
# produce reports, such as 'analyze_abundance', have no counterpart in the app. Only the
# search parameters that Classic's forms and links generate are counted (see
# coll_search_params below). Others, such as 'goodrequest' which gets a request through
# nginx's checks for scraping, are ignored. A search for displaying or editing is
# redirected to the app's '#search:' if the app can do it (see coll_search_args below).
# That URL is made absolute, because Dancer unescapes a relative one, which would break
# the search parameters.
# [Added by Claude under the guidance of Michael McClennen]

my %COLL_APP_MODE = ( '' => 'display', view => 'display', basic => 'display',
		      edit => 'edit', add => 'add',
		      edit_occurrence => 'occs', occurrence_list => 'occs',
		      reid => 'occs', reclassify_occurrence => 'occs' );

sub coll_app_url {
    
    my ($q) = @_;
    
    my %params = $q->Vars;
    my $type = $params{type} // '';
    my $mode = $COLL_APP_MODE{$type};
    
    # The links in Classic's result list give 'a=basicCollectionSearch' with the type of
    # the search, and are always for displaying the collection.
    
    $mode = 'display' if ($params{a} // '') eq 'basicCollectionSearch';
    
    return unless $mode;
    
    my ($collection_no) = ($params{collection_no} // '') =~ /^\s*(\d+)\s*$/;
    
    if ( $collection_no && $collection_no > 0 )
    {
	$mode = 'display' if $mode eq 'add';
	return "/app/collections#$mode=$collection_no";
    }
    
    if ( coll_search_params(\%params) )
    {
	return unless $mode eq 'display' || $mode eq 'edit';
	
	my $search = coll_search_args(\%params, $q) or return;
	
	$search .= '&mode=edit' if $mode eq 'edit';
	
	return request->uri_base . "/app/collections#search:$search";
    }
    
    return $mode eq 'display' ? "/app/collections#search" : "/app/collections#$mode";
}


# coll_search_args ( params, q )
# 
# Return the parameters of a Classic collection search, given as a hash, as the
# parameters of the hash fragment '#search:' in the collections app. Nothing is returned
# if there are no search parameters, or if any of them has no counterpart in the app, so
# that the search is done here. Parameters other than the ones that Classic's forms and
# links generate are ignored. The parameters of the search form, of
# basicCollectionSearch, and of the links that Classic makes to displayCollResults are
# translated. Classic takes a single number given as a collection name to be a number,
# a name or a collection date; the app takes it to be a collection number. A sort order
# that the app does not have is dropped. The request q gives the prefix of a taxon number.
# [Added by Claude under the guidance of Michael McClennen]

# The search parameters that Classic's forms and links generate: the ones that are
# translated, and the ones that the app has nothing for. Any other parameter is ignored.

my %COLL_SEARCH_TRANSLATED = map { $_ => 1 }
    qw(collection_list collection_names collection_name quick_search reference_no
       taxon_name taxon_no country continent _continent state county
       max_interval min_interval eml_max_interval eml_min_interval timerule
       max_interval_no min_interval_no
       group_formation_member geological_group formation member environment lithologies
       person_reversed authorizer_reversed enterer_reversed modifier_reversed person_type
       field_name field_includes research_group sortby sortorder);

my %COLL_SEARCH_UNSUPPORTED = map { $_ => 1 }
    qw(collection_no taxon_list uses_timescale lithification specimen_count
       occurrences_authorizer_no);


# coll_search_params ( params )
# 
# Return the names of the search parameters in the given hash that have a value, whether
# or not the app can do the same search. [Changed by Claude under the guidance of Michael
# McClennen: an identifier of 0, such as 'taxon_no=0', means none, and is ignored.]

sub coll_search_params {
    
    my ($params) = @_;
    
    return grep { defined $params->{$_} && $params->{$_} ne '' &&
		  ! ( /_no$/ && $params->{$_} =~ /^\s*0+\s*$/ ) &&
		  ( $COLL_SEARCH_TRANSLATED{$_} || $COLL_SEARCH_UNSUPPORTED{$_} ) }
	keys %$params;
}

my %COLL_SEARCH_TIMERULE = ( contained => 'contain', contain => 'contain',
			     major => 'major', defined => 'defined' );

my %COLL_SEARCH_PERSON = ( person_reversed => '', authorizer_reversed => 'authorizer',
			   enterer_reversed => 'enterer', modifier_reversed => 'modifier' );

my %COLL_SEARCH_PERSON_TYPE = ( authorizer => 'authorizer', student => 'authorizer',
				enterer => 'enterer', modifier => 'modifier', any => 'any' );

my %COLL_SEARCH_ORDER = ( collection_no => 'id', collection_name => 'name',
			  reference_no => 'ref', geography => 'country',
			  occurrences => 'occs', created => 'created',
			  modified => 'modified' );

my %COLL_SEARCH_STRAT = ( geological_group => 'Gp', formation => 'Fm', member => 'Mbr' );

sub coll_search_args {
    
    my ($params, $q) = @_;
    
    # A search parameter that is not translated keeps the search here.
    
    my %p;
    
    foreach my $field ( coll_search_params($params) )
    {
	return unless $COLL_SEARCH_TRANSLATED{$field};
	$p{$field} = $params->{$field};
    }
    
    my @args;
    
    # A list of collection numbers and ranges is given to the app as numbers. A name from
    # basicCollectionSearch that ends with the rank of a stratum is a stratum.
    
    if ( defined(my $list = delete $p{collection_list}) )
    {
	return unless $list =~ /^[\d\s,]+$/;
	$list =~ s/\s+//g;
	push @args, [ coll_id => $list ];
    }
    
    foreach my $field ( 'collection_names', 'collection_name', 'quick_search' )
    {
	my $name = delete $p{$field} // next;
	
	if ( $name =~ /^[\d\s,-]+$/ )
	{
	    $name =~ s/\s+//g;
	    push @args, [ coll_id => $name ];
	}
	
	elsif ( $field ne 'collection_names' &&
		$name =~ /^(.+?) (?:group|grp|formation|fm|member|mbr)$/i )
	{
	    push @args, [ strat => $1 ];
	}
	
	else
	{
	    push @args, [ name => $name ];
	}
    }
    
    if ( defined(my $ref = delete $p{reference_no}) )
    {
	return unless $ref =~ /^[\d\s,]+$/;
	$ref =~ s/\s+//g;
	push @args, [ ref_id => $ref ];
    }
    
    # [Changed by Claude under the guidance of Michael McClennen: a taxon number is sent
    # as 'taxon', and the app gives it to the API as 'base_id'. As in getCollections, it
    # selects the taxon and its children, and wins over a taxon name. Its prefix 'txn' or
    # 'var' is kept, and a bare number is given the prefix 'txn'.]
    
    if ( defined(my $taxon_no = delete $p{taxon_no}) )
    {
	my ($prefix, $num) = $taxon_no =~ /^(?:(txn|var):)?([1-9]\d*)$/i or return;
	$prefix = lc($prefix || ($q && $q->id_prefix('taxon_no')) || 'txn');
	delete $p{taxon_name};
	push @args, [ taxon => "$prefix:$num" ];
    }
    
    push @args, [ taxon => delete $p{taxon_name} ] if defined $p{taxon_name};
    
    # Classic selects collections that are in both the country and the continent, so the
    # continent adds nothing when a country is given.
    
    my $continent = delete $p{continent} // delete $p{_continent};
    delete $p{_continent};
    
    if ( my $cc = delete $p{country} // $continent )
    {
	push @args, [ cc => $cc ];
    }
    
    push @args, [ state => delete $p{state} ] if defined $p{state};
    push @args, [ county => delete $p{county} ] if defined $p{county};
    
    # The time interval names may have a prefix such as 'Early' from a separate menu. The
    # app takes ages only as whole numbers. An interval may also be given by number, as
    # 'max_interval_no' or 'min_interval_no', which is used only if there is no name, as
    # Classic does. The app takes it as an identifier such as 'int:25'.
    
    my $eml_max = delete $p{eml_max_interval};
    my $eml_min = delete $p{eml_min_interval};
    my $timerule = delete $p{timerule};
    
    foreach my $i ( [ 'max_interval', $eml_max, 'early' ], [ 'min_interval', $eml_min, 'late' ] )
    {
	my $interval = delete $p{$i->[0]};
	my $interval_no = delete $p{"$i->[0]_no"};
	
	if ( defined $interval )
	{
	    return if $interval =~ /^[\d.]+$/ && $interval !~ /^\d+$/;
	    
	    $interval = "$i->[1] $interval" if $i->[1] && $interval !~ /^\d+$/;
	}
	
	elsif ( defined $interval_no )
	{
	    return unless $interval_no =~ /^\d+$/ && $interval_no > 0;
	    
	    $interval = "int:$interval_no";
	}
	
	else
	{
	    next;
	}
	
	push @args, [ $i->[2] => $interval ];
	
	if ( $timerule )
	{
	    my $rule = $COLL_SEARCH_TIMERULE{$timerule} // return;
	    push @args, [ timerule => $rule ] unless grep { $_->[0] eq 'timerule' } @args;
	}
    }
    
    # The app has a single field for strata, which takes a list of names. A stratum of a
    # particular rank is given with the abbreviation of the rank. The API requires a
    # collection to match the names of each rank given, as Classic does, so a group and a
    # formation together select that formation in that group. A name containing a comma
    # cannot be given, and the values NULL_OR_EMPTY and NOT_NULL_OR_EMPTY have no
    # counterpart.
    # [Changed by Claude under the guidance of Michael McClennen: names of several ranks
    # are given as a list. Only one could be given before.]
    
    my @strata;
    
    foreach my $field ( 'group_formation_member', 'geological_group', 'formation', 'member' )
    {
	my $stratum = delete $p{$field} // next;
	
	return if $stratum =~ /NULL_OR_EMPTY|,/ || grep { $_->[0] eq 'strat' } @args;
	
	$stratum .= " $COLL_SEARCH_STRAT{$field}" if $COLL_SEARCH_STRAT{$field};
	push @strata, $stratum;
    }
    
    push @args, [ strat => join(',', @strata) ] if @strata;
    
    # The broad paleoenvironments that Classic recognizes, in the order in which it checks
    # for them, are paleoenvironment types in the app. Specific paleoenvironments are not.
    
    if ( defined(my $env = delete $p{environment}) )
    {
	my $envtype = $env =~ /general/i ? undef
		    : $env =~ /terrestrial/i ? 'terrestrial'
		    : $env =~ /^marine/i ? 'marine'
		    : $env =~ /siliciclastic/i ? 'silicic'
		    : $env =~ /carbonate/i ? 'carbonate'
		    : $env =~ /^(lacustrine|fluvial|karst|reef|offshore)$/i ? lc $1
		    : $env =~ /^marginal.marine$/i ? 'marginal'
		    : $env =~ /^shallow.subtidal$/i ? 'stshallow'
		    : $env =~ /^deep.subtidal$/i ? 'stdeep'
		    : $env =~ /^slope.basin$/i ? 'slope,basin'
		    : undef;
	
	return unless $envtype;
	push @args, [ envtype => $envtype ];
    }
    
    push @args, [ lithology => delete $p{lithologies} ] if defined $p{lithologies};
    
    # Names of people are given as 'Last, F.', and the API expects 'F. Last'. The person
    # type 'student' is searched as an authorizer, as Classic does.
    
    my $person_type = delete $p{person_type};
    my @people = grep { defined $p{$_} } keys %COLL_SEARCH_PERSON;
    
    if ( @people )
    {
	return if @people > 1;
	
	my $person = delete $p{$people[0]};
	my $type = $COLL_SEARCH_PERSON{$people[0]} ||
	    $COLL_SEARCH_PERSON_TYPE{$person_type // 'authorizer'} // return;
	
	$person = "$2 $1" if $person =~ /^\s*(.+?)\s*,\s*(.+?)\s*$/;
	push @args, [ person => $person ];
	push @args, [ person_type => $type ] unless $type eq 'authorizer';
    }
    
    # Classic ignores a field value without a field name. The field 'assembl_comps' is
    # called 'size_classes' in the app.
    
    my $field_name = delete $p{field_name};
    
    if ( defined(my $value = delete $p{field_includes}) )
    {
	if ( $field_name )
	{
	    $field_name = 'size_classes' if $field_name eq 'assembl_comps';
	    push @args, [ md_field => $field_name ], [ md_value => $value ];
	}
    }
    
    push @args, [ resgroup => delete $p{research_group} ] if defined $p{research_group};
    
    # There must be something to search for.
    
    my $sortby = delete $p{sortby} // '';
    my $sortorder = delete $p{sortorder} // '';
    
    return unless @args;
    
    if ( my $order = $COLL_SEARCH_ORDER{$sortby} )
    {
	my $desc = $sortorder =~ /desc/i;
	
	push @args, [ order => $order . ($desc ? '.desc' : '.asc') ]
	    unless $order eq 'id' && ! $desc;
    }
    
    return join('&', map { $_->[0] . '=' . uri_escape_utf8($_->[1]) } @args);
}



# User submits completed collection search form
# System displays matching collection results
# Called during collections search, and by displayReIDForm() routine.
sub displayCollResults {
    
    my ($q, $s, $dbt, $hbo, $dataRows) = @_;
    
    # [Added by Claude under the guidance of Michael McClennen: a request for a single
    # collection, or with no search parameters, is redirected to the collections
    # app (see coll_app_url below). The links in the result list below go to this action
    # with 'a=basicCollectionSearch' and a collection number. Internal calls that pass in
    # result rows are not redirected.]
    
    if ( ! $dataRows && ( my $url = coll_app_url($q) ) )
    {
	return redirect $url, 303;
    }
    
    my $output = '';
    
    # dataRows might be passed in by basicCollectionSearch
    # my $dataRows = shift;
    
    my $ofRows;
    if ( $dataRows && ref $dataRows eq 'ARRAY' )	{
	$ofRows = scalar(@$dataRows);
    }
    
    # return if PBDB::PBDBUtil::checkForBot();
    
    # if ( ! $s->get('enterer') && $q->param('type') eq "reclassify_occurrence" )    {
    # 	$output .= $hbo->stdIncludes( $PAGE_TOP );
    # 	$output .= "<center>\n<p class=\"pageTitle\">Sorry!</p>\n";
    # $output .= "<p>You can't reclassify occurrences unless you <a href=\"https://paleobiodb.org/account\">login</a> first.</p>\n</center>\n";
    # 	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
    # 	return;
    # }
    
    logRequest($s,$q);
    
    my $limit = $q->param('limit') || 30 ;
    my $rowOffset = $q->param('rowOffset') || 0;
    
    # limit passed to permissions module
    my $perm_limit;
    
    # effectively don't limit the number of collections put into the
    #  initial set to examine when adding a new one
    
    if ( $q->param('type') eq "add" )
    {
	#		$perm_limit = 1000000;
	$perm_limit = $limit + $rowOffset;
    } 
    
    else
    {
	# [Changed by Claude under the guidance of Michael McClennen: the types
	# 'count_occurrences', 'most_common', and 'occurrence_table' are removed.]
	
	if ($q->param("type") =~ /occurrence_list/ ||
            $q->param('taxon_name') && ($q->param('type') eq "reid" ||
                                        $q->param('type') eq "reclassify_occurrence")) {
            # We're passing the collection_nos directly to the functions, so pass all of them                                            
	    $perm_limit = 1000000000;
	} else {
	    $perm_limit = $limit + $rowOffset;
	}
    }
    
    my $type = $q->param('type');
    
    $type = 'view' if $q->param('view');
    
    unless ( $type )
    {
	my %queue = $s->dequeue();		# Most of 'em are queued
	$type = $queue{type} || 'view';
    }
    
    my $exec_url = ($type =~ /view/) ? "" : $WRITE_URL;
    
    # [Changed by Claude under the guidance of Michael McClennen: the type 'most_common'
    # is removed.]
    
    my $action = ($type eq "add") ? "displayCollectionDetails"
	       : ($type eq "edit") ? "displayCollectionForm"
	       : ($type eq "view") ? "displayCollectionDetails"
	       : ($type eq "edit_occurrence") ? "displayOccurrenceAddEdit"
	       : ($type eq "occurrence_list") ? "displayOccurrenceListForm"
#              : ($type eq "analyze_abundance") ? "rarefyAbundances"
	       : ($type eq "reid") ? "displayOccsForReID"
	       : ($type eq "reclassify_occurrence") ?  "startDisplayOccurrenceReclassify"
	       : "displayCollectionDetails";

	# GET COLLECTIONS
	# Build the SQL
	# which function to use depends on whether the user is adding a collection
    my $sql;
    
    my ($errors,$warnings) = ([],[]);
    
    if ( $q->param('type') eq "add" )
    {
	# you won't have an in list if you are adding
	($dataRows,$ofRows) = PBDB::CollectionEntry::processCollectionsSearchForAdd($q, $s, $dbt, $hbo);
	
	unless ( ref $dataRows )
	{
	    return displaySearchCollsForAdd($q, $s, $dbt, $hbo);
	}
    } 
    
    elsif ( ! $dataRows )
    {
	my %options = $q->Vars();
	
	my $fields = ["authorizer", "country", "state", "max_interval_no", "min_interval_no",
		      "collection_aka","collectors","collection_dates"];
	
	if ($type eq "reclassify_occurrence" || $type eq "reid")
	{
	    # Want to not get taxon_nos when reclassifying. Otherwise, if the
	    # taxon_no is set to zero, how will you find it?
	    $options{'no_authority_lookup'} = 1;
	    $options{'match_subgenera'} = 1;
	}
	
	$options{'limit'} = $perm_limit;
	
	# Do a looser match against old ids as well
	
	$options{'include_old_ids'} = 1;
	
	# Even if we have a match in the authorities table, still match against
	# the bare occurrences/reids  table
	
	$options{'include_occurrences'} = 1;
	
	if ($q->param("taxon_list"))
	{
	    my @in_list = split(/,/,$q->param('taxon_list'));
	    $options{'taxon_list'} = \@in_list if (@in_list);
	}
	
	if ( $options{view} =~ /standard/ )
	{
	    $options{sortby} ||= 'collection_no';
	    $options{limit} ||= 30;
	}
	
	$options{'calling_script'} = "displayCollResults";
	
	($dataRows,$ofRows,$errors) = 
	    PBDB::Collection::getCollections($dbt, $s, \%options, $fields);
	
	if ( ref $errors eq 'ARRAY' && @$errors )
	{
	    return displaySearchColls($q, $s, $dbt, $hbo, $errors);
	}
    }
    
    # DISPLAY MATCHING COLLECTIONS
    my @dataRows;
    
    if ( $dataRows && ref $dataRows eq 'ARRAY' )
    {
	@dataRows = @$dataRows;
    }
    
    my $displayRows = scalar(@dataRows);	# get number of rows to display
    
    # [Changed by Claude under the guidance of Michael McClennen: the types
    # 'count_occurrences', 'most_common', and 'occurrence_table' are removed. The routines
    # that displayed their results no longer existed, so they gave a 500 error.]
    
    if ( $displayRows > 1  || ($displayRows == 1 && $type eq "add"))
    {
	# go right to the chase with ReIDs if a taxon_rank was specified
	if ($q->param('taxon_name') && ($q->param('type') eq "reid" ||
                                        $q->param('type') eq "reclassify_occurrence"))
	{
	    # get all collection #'s and call displayOccsForReID
	    my @colls;
	    
	    foreach my $row (@dataRows)
	    {
		push(@colls , $row->{collection_no});
	    }
	    
	    if ($q->param('type') eq 'reid')
	    {
		return displayOccsForReID($q, $s, $dbt, $hbo, \@colls);
	    }
	    
	    else
	    {
		return startDisplayOccurrenceReclassify($q,$s,$dbt,$hbo,\@colls);
	    }
	}
	
	$output .= $hbo->stdIncludes( $PAGE_TOP );
	
	# Display header link that says which collections we're currently viewing
	if (@$warnings) {
	    $output .= "<div align=\"center\">".PBDB::Debug::printWarnings($warnings)."</div>";
	}
	
	$output .= "<center>";
	
	if ($ofRows > 1)
	{
	    $output .= "<p class=\"pageTitle\">There are $ofRows matches\n";
	    
	    if ($ofRows > $limit)
	    {
		$output .= " - here are";
		
		if ($rowOffset > 0)
		{
		    $output .= " rows ".($rowOffset+1)." to ";
		    my $printRows = ($ofRows < $rowOffset + $limit) ? $ofRows : $rowOffset + $limit;
		    $output .= $printRows;
		}
		
		else
		{
		    $output .= " the first ";
		    my $printRows = ($ofRows < $rowOffset + $limit) ? $ofRows : $rowOffset + $limit;
		    $output .= $printRows;
		    $output .= " rows";
		}
	    }
	    
	    $output .= "</p>\n";
	}
	
	elsif ( $ofRows == 1 )
	{
	    $output .= "<p class=\"pageTitle\">There is exactly one match</p>\n";
	}
	
	else
	{
	    $output .= "<p class=\"pageTitle\">There are no matches</p>\n";
	}
	
	$output .= "</center>\n";
	
	$output .= qq|<div class="displayPanel" style="margin-left: auto; margin-right: auto; padding: 0.5em; padding-left: 1em;">
	<table class="small" border="0" cellpadding="4" cellspacing="0">|;

	# print columns header
	$output .= qq|<tr>
<th>Collection</th>
<th align=left>Authorizer</th>
<th align=left nowrap>Collection name</th>
<th align=left>Reference</th>
|;
	
	$output .= "<th align=left>Distance</th>\n" if ($type eq 'add');
	$output .= "</tr>\n\n";
	
        # Make non-editable links not highlighted  
        my ($p,%is_modifier_for); 
        if ($type eq 'edit') { 
            $p = PBDB::Permissions->new($s,$dbt);
            # %is_modifier_for = %{$p->getModifierList()};
        }

	# Loop through each data row of the result set
        my %seen_ref;
        my %seen_interval;
        
	for(my $count=$rowOffset;$count<scalar(@dataRows) && $count < $rowOffset+$limit;$count++)
	{
            my $dataRow = $dataRows[$count];
	    
	    # Get the reference_no of the row
	    
            my $reference;
	    
            if ($seen_ref{$dataRow->{'reference_no'}})
	    {
                $reference = $seen_ref{$dataRow->{'reference_no'}};
            }
	    
	    else
	    {
                my $sql = "SELECT reference_no,author1last,author2last,otherauthors,pubyr FROM refs WHERE reference_no=".$dataRow->{'reference_no'};
                my $ref = ${$dbt->getData($sql)}[0];
                # Build the reference string
                $reference = PBDB::Reference::formatShortRef($ref,'alt_pubyr'=>1, 'link_id'=>1);
                $seen_ref{$dataRow->{'reference_no'}} = $reference;
            }
	    
	    # Build a short descriptor of the collection's time place
	    # first part JA 7.8.03
	    
	    my $timeplace = '';
	    
	    if ( $dataRow->{max_interval_no} )
	    {
		$timeplace = PBDB::Timescales::collectionIntervalLabel($dataRow->{max_interval_no},
						     $dataRow->{min_interval_no});
		$timeplace .= " - ";
	    }
	    
            # if ($seen_interval{$dataRow->{'max_interval_no'}." ".$dataRow->{'min_interval_no'}}) {
            #     $timeplace = $seen_interval{$dataRow->{'max_interval_no'}." ".$dataRow->{'min_interval_no'}}." - ";
            # } elsif ( $dataRow->{'max_interval_no'} > 0 )	{
            #     my @intervals = ();
            #     push @intervals, $dataRow->{'max_interval_no'} if ($dataRow->{'max_interval_no'});
            #     push @intervals, $dataRow->{'min_interval_no'} if ($dataRow->{'min_interval_no'} && $dataRow->{'min_interval_no'} != $dataRow->{'max_interval_no'});
            #     my $max_lookup;
            #     my $min_lookup;
            #     if (@intervals) {
            #         my $t = new PBDB::TimeLookup($dbt);
            #         my $lookup = $t->lookupIntervals(\@intervals,['interval_name','ten_my_bin']);
            #         $max_lookup = $lookup->{$dataRow->{'max_interval_no'}};
            #         if ($dataRow->{'min_interval_no'} && $dataRow->{'min_interval_no'} != $dataRow->{'max_interval_no'}) {
            #             $min_lookup = $lookup->{$dataRow->{'min_interval_no'}};
            #         } 
            #     }
            #     $timeplace .= "<nobr>" . $max_lookup->{'interval_name'} . "</nobr>";
            #     if ($min_lookup) {
            #         $timeplace .= "/<nobr>" . $min_lookup->{'interval_name'} . "</nobr>"; 
            #     }
            #     if ($max_lookup->{'ten_my_bin'} && (!$min_lookup || $min_lookup->{'ten_my_bin'} eq $max_lookup->{'ten_my_bin'})) {
            #         $timeplace .= " - <nobr>$max_lookup->{'ten_my_bin'}</nobr> ";
            #     }
            #     $timeplace .= " - ";

            # }
			# $timeplace =~ s/\/(Lower|Upper)//g;

	    # rest of timeplace construction JA 20.8.02
	    if ( $dataRow->{"state"} && $dataRow->{"country"} eq "United States" )	{
		$timeplace .= $dataRow->{"state"};
	    } else	{
		$timeplace .= $dataRow->{"country"};
	    }
	    
	    # should it be a dark row, or a light row?  Alternate them...
	    if ( $count % 2 == 0 ) {
		$output .= "<tr class=\"darkList\">";
	    } else {
		$output .= "<tr>";
	    }
	    
            if ( $type ne 'edit' || 
		 $type eq 'edit' && ($s->get("superuser") ||
				     $s->get("role" =~ /^auth|^ent|^stud/)) )
				     # ($s->get('authorizer_no') && 
				     #  $s->get("authorizer_no") == $dataRow->{'authorizer_no'}) ||
				     # $is_modifier_for{$dataRow->{'authorizer_no'}}) )
	    {
                # This needs re-coding to make the html anchor work - jpjenk
                if ( $q->param('basic') =~ /yes/i && $type eq "view" || $q->param('view') =~ /standard/ )
		{
                    $output .= "<td align=center valign=top><a href=\"$exec_url?a=basicCollectionSearch&amp;collection_no=$dataRow->{collection_no}";
                }
		
		else
		{
                    $output .= "<td align=center valign=top><a href=\"$exec_url?a=$action&amp;collection_no=$dataRow->{collection_no}";
                }
		
                # for collection edit:
		
                if ( $q->param('use_primary') )
		{
                    $output .= "&use_primary=yes";
                }
                
                # These may be useful to displayOccsForReID
		
                if ( $q->param('genus_name') )
		{
                    $output .= "&genus_name=".$q->param('genus_name');
                }
                
                if( $q->param('species_name') )
		{
                    $output .= "&species_name=".$q->param('species_name');
                }
		
                if ( $q->param('occurrences_authorizer_no') )
		{
                    $output .= "&occurrences_authorizer_no=".$q->numeric_param('occurrences_authorizer_no');
                }
                
		$output .= "\">$dataRow->{collection_no}</a></td>";
		
            }
	    
	    else
	    {	
                # Don't link it if if we're in edit mode and we don't have permission
                $output .= "<td align=center valign=top>$dataRow->{collection_no}</td>";
            }
	    
            my $collection_names = $dataRow->{'collection_name'};
	    
            if ( $dataRow->{'collection_aka'} || $dataRow->{'collectors'} || 
		 $dataRow->{'collection_dates'} )
	    {
                $collection_names .= " (";
            }
	    
            if ( $dataRow->{'collection_aka'} )
	    {
                $collection_names .= "= $dataRow->{collection_aka}";
		
                if ( $dataRow->{'collectors'} || $dataRow->{'collection_dates'} )
		{
                    $collection_names .= " / ";
                }
            }
	    
            if ( $dataRow->{'collectors'} || $dataRow->{'collection_dates'} )
	    {
                $collection_names .= "coll.";
            }
            
	    if ( $dataRow->{'collectors'} )
	    {
                my $collectors = " ";
                $collectors .= $dataRow->{'collectors'};
                $collectors =~ s/ \(.*\)//g;
                $collectors =~ s/ and / \& /g;
                $collectors =~ s/(Dr\.)(Mr\.)(Prof\.)//g;
                $collectors =~ s/\b[A-Za-z]([A-Za-z\.]|)\b//g;
                $collectors =~ s/\.//g;
                $collection_names .= $collectors;
            }
	    
            if ( $dataRow->{'collection_dates'} )
	    {
                my $years = " ";
                $years .= $dataRow->{'collection_dates'};
                $years =~ s/[A-Za-z\.]//g;
                $years =~ s/([^\-]) \b[0-9]([0-9]|)\b/$1/g;
                $years =~ s/^( |),//;
                $collection_names .= $years;
            }
	    
            if ( $dataRow->{'collection_aka'} || $dataRow->{'collectors'} ||
		 $dataRow->{'collection_dates'} )
	    {
                $collection_names .= ")";
            }
	    
            if ( $dataRow->{'old_id'} )
	    {
                $timeplace .= " - old id";
            }
	    
            $output .= "<td valign=top nowrap>$dataRow->{authorizer}</td>\n";
            $output .= qq|<td valign="top" style="padding-left: 0.5em; text-indent: -0.5em;"><span style="padding-right: 1em;">${collection_names}</span> <span class="tiny"><i>${timeplace}</i></span></td>
|;
            $output .= "<td valign=top nowrap>$reference</td>\n";
            $output .= "<td valign=top align=center>".int($dataRow->{distance})." km </td>\n" if ($type eq 'add');
            $output .= "</tr>";
	}
	
	$output .= "</table>\n</div>\n";
    }
    
    # if only one row to display...
    
    elsif ( $displayRows == 1 )
    { 
	$q->param(collection_no=>$dataRows[0]->{collection_no});
	
	if ( $q->param('basic') =~ /yes/i && $type eq "view" || $q->param('view') =~ /standard/ )
	{
	    my $output = $hbo->stdIncludes($PAGE_TOP);
	    $output .= PBDB::Collection::basicCollectionInfo($dbt,$q,$s,$hbo);
	    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
	    return $output;
	}
	
	# Do the action directly if there is only one row
	
	return execAction($q, $s, $dbt, $hbo, $action);
	
    }
    
    # If this is an add, and there are no matching results, display the
    # collection form.
    
    elsif ( $type eq "add" )
    {
	$hbo->pageTitle('PBDB Enter Collection');
	
	return displayCollectionForm($q, $s, $dbt, $hbo);
    }
    
    # Otherwise, there are no results, so display the search form again.
    
    else
    {
	my $error = "Your search produced no matches: please try again";
	return displaySearchColls($q, $s, $dbt, $hbo, $error);
    }
    
    ###
    # Display the footer links
    ###
    $output .= "<center><p>";

    # this q2  var is necessary because the processCollectionSearch
    # method alters the CGI object's internals above, and deletes some fields 
    # so, we create a new CGI object with everything intact
    my $q2 = PBDB::Request->new(request->method, scalar(params), request->uri);
    
    my @params = $q2->param;
    my $getString = "rowOffset=".($rowOffset+$limit);
    foreach my $param_key (@params) {
        if ($param_key ne "rowOffset") {
            if ($q2->param($param_key) ne "") {
                $getString .= "&".uri_escape_utf8($param_key // '')."=".uri_escape_utf8($q2->param($param_key) // '');
            }
        }
    }

    if (($rowOffset + $limit) < $ofRows) {
        my $numLeft;
        if (($rowOffset + $limit + $limit) > $ofRows) { 
            $numLeft = "the last " . ($ofRows - $rowOffset - $limit);
        } else {
            $numLeft = "the next " . $limit;
        }
        $output .= "<a href=\"$exec_url?$getString\"><b>View $numLeft matches</b></a> - ";
	
	my $getAll = $getString;
	$getAll =~ s/\browOffset=\d+&?//;
	$getAll =~ s/\blimit=\d+/limit=10000/;
	
	$output .= "<a href=\"$exec_url?$getAll\"><b>View all</b></a> - ";
    } 

	if ( $type eq "add" )	{
		$output .= makeObAnchor("displaySearchCollsForAdd", "type=add", "Do another search");
	} else	{
		$output .= makeObAnchor("displaySearchColls", "type=$type", "Do another search");
	}

    $output .= "</center></p>";
    # End footer links


	if ( $type eq "add" ) {
		$output .= qq|<form action="$exec_url">\n|;

		# stash the lat/long coordinates to be populated on the
		#  entry form JA 6.4.04
		my @coordfields = ("latdeg","latmin","latsec","latdec","latdir",
				"lngdeg","lngmin","lngsec","lngdec","lngdir");
		for my $cf (@coordfields)	{
			if ( $q->param($cf) )	{
				$output .= "<input type=\"hidden\" name=\"$cf\" value=\"";
				$output .= $q->param($cf) . "\">\n";
			}
		}

		$output .= qq|<input type="hidden" name="action" value="displayCollectionForm">
|;
		$output .= qq|<center>\n<input type=submit value="Add a new collection">|;
		$output .= "</center>\n</form>\n";
	}
		
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Collection Results');
    
    return $output;
} # end sub displayCollResults


sub displayCollectionForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # Have to be logged in
    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
        # login("Please log in first.");
        # return;
    }

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::CollectionEntry::displayCollectionForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Enter Collection');
    
    return $output;
}

sub processCollectionForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
        # login("Please log in first.");
        # return;
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::CollectionEntry::processCollectionForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Collection Saved');
    
    return $output;
}

sub displayCollectionDetails {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Added by Claude under the guidance of Michael McClennen: a collection given by
    # number is displayed in the collections app.]
    
    my $collection_no = $q->numeric_param('collection_no');
    
    return redirect "/app/collections#display=$collection_no", 303
	if $collection_no && $collection_no > 0;
    
    logRequest($s,$q);

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::CollectionEntry::displayCollectionDetails($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Collection');
    
    return $output;
}

sub displayMapOfCollection {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $collection_no = $q->numeric_param('collection_no');
    
    die "Collection not found.\n" unless $collection_no > 0;
    
    my $sql = "SELECT lat, latdir, latdeg, latmin, latsec, lng, lngdir, lngdeg, lngmin, lngsec
		FROM collections WHERE collection_no=$collection_no";
    
    my $dbh = $dbt->dbh;
    
    my @data = @{$dbt->getData($sql)};
    
    $hbo->pageTitle('PBDB Collection Map');
    
    $q->param('display_header', 'NO');
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('collection_map', $data[0]);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
}

# sub rarefyAbundances {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     return if PBDB::PBDBUtil::checkForBot();
#     logRequest($s,$q);

#     my $output = $hbo->stdIncludes($PAGE_TOP);
#     $output .= PBDB::Collection::rarefyAbundances($dbt,$q,$s,$hbo);
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
#     return $output;
# }

sub displayCollectionEcology	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
	return if PBDB::PBDBUtil::checkForBot();
	logRequest($s,$q);
	
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Collection::displayCollectionEcology($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Collection Ecology');
    
    return $output;
}

sub explainAEOestimate	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
	return if PBDB::PBDBUtil::checkForBot();
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Collection::explainAEOestimate($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_TOP);
    
    $hbo->pageTitle('PBDB AEO Estimate');
    
    return $output;
}

# PS 11/7/2005
#
# Generic opinions earch handling form.
# Flow of this is a little complicated
#
sub submitOpinionSearch {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    if ($q->param('taxon_name')) {
        $q->param('goal'=>'opinion');
        $output .= processTaxonSearch($q,$s,$dbt,$hbo);
    } else {
        $q->param('goal'=>'opinion');
        $output .= PBDB::Opinion::displayOpinionChoiceForm($q, $s, $dbt, $hbo);
    }
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Opinion Results');
    
    return $output;
}

# JA 17.8.02
#
# Generic authority search handling form, used as a front end for:
#  add/edit authority, add/edit opinion, add image, add ecology data, search by ref no
#
# Edited by rjp 1/22/2004, 2/18/2004, 3/2004
# Edited by PS 01/24/2004, accept reference_no instead of taxon_name optionally
#
sub submitTaxonSearch {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= processTaxonSearch($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Taxon Results');
    
    return $output;
}

sub processTaxonSearch {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = '';
    my $dbh = $dbt->dbh;
	# check for proper spacing of the taxon..
	my $errors = PBDB::Errors->new();
	$errors->setDisplayEndingMessage(0); 

    if ($q->param('taxon_name')) {
        if (! PBDB::Taxon::validTaxonName($q->param('taxon_name'))) {
            $errors->add("Ill-formed taxon name.  Check capitalization and spacing.");
        }
    }

    # Try to find this taxon in the authorities table
    
    my %options;
    if ($q->param('taxon_name')) {
        $options{'taxon_name'} = $q->param('taxon_name');
    } else {
        if ($q->param("authorizer_reversed")) {
            my $sql = "SELECT person_no FROM person WHERE name LIKE ".$dbh->quote(PBDB::Person::reverseName($q->param('authorizer_reversed')));
            my $authorizer_no = ${$dbt->getData($sql)}[0]->{'person_no'};
            if (!$authorizer_no) {
                $errors->add($q->param('authorizer_reversed')." is not a valid authorizer. Format like 'Sepkoski, J.'");
            } else {
                $options{'authorizer_no'} = $authorizer_no;
            }
        }
        if ($q->param('created_year')) {
            my ($yyyy,$mm,$dd) = ($q->param('created_year'),$q->param('created_month'),$q->param('created_day'));
            my $date = sprintf("%d-%02d-%02d 00:00:00",$yyyy,$mm,$dd);
            $options{'created'}=$date;
            $options{'created_before_after'}=$q->param('created_before_after');
        }
        $options{'author'} = $q->param('author');
        $options{'pubyr'} = $q->param('pubyr');
        $options{'reference_no'} = $q->numeric_param('reference_no');
    }
    if (keys %options == 0) {
        $errors->add("You must fill in at least one field");
    }

    if ($errors->count()) {
	$output = $hbo->stdIncludes($PAGE_TOP);
	$output .= $errors->errorMessage();
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
	return $output;
    }
    
    # Denormalize with the references table automatically
    $options{'get_reference'} = 1;
    # Also match against subgenera if the user didn't explicity state the genus
    $options{'match_subgenera'} = 1;

    # Schroeter originally didn't group variants with this option when users
    #  were looking for authority entries, but that's actually needless and
    #  confusing; should have changed it years ago... JA 7.5.13
    $options{'remove_rank_change'} = 1;
    
    my $goal = $q->param('goal');
    my $taxon_name = $q->param('taxon_name');
    my $next_action = 
          ($goal eq 'authority')  ? 'displayAuthorityForm' 
        : ($goal eq 'opinion')    ? 'displayOpinionChoiceForm'
        : ($goal eq 'cladogram')  ? 'displayCladogramChoiceForm'
#        : ($goal eq 'image')      ? 'displayLoadImageForm'
        : ($goal eq 'ecotaph')    ? 'startPopulateEcologyForm'
        : ($goal eq 'ecovert')    ? 'startPopulateEcologyForm'
        : croak("Unknown goal given in submit taxon search");
    
    if ( $goal eq 'authority' || $goal eq 'opinion' )	{
        $options{'ignore_common_name'} = "YES";
    }
    if ( ( $goal eq 'authority' || $goal eq 'opinion' ) && $q->param('taxon_name') =~ / \(.*\)/ )	{
        $options{'match_subgenera'} = "";
    }
    
    my @results = PBDB::TaxonInfo::getTaxa($dbt,\%options,['*']);
    # If there were no matches, present the new taxon entry form immediately
    # We're adding a new taxon
    if (scalar(@results) == 0) {
	$output = $hbo->stdIncludes($PAGE_TOP);
        if ($q->param('goal') eq 'authority') {
            # Try to see if theres any near matches already existing in the DB
            if ($q->param('taxon_name')) {
                my ($g,$sg,$sp) = PBDB::Taxon::splitTaxon($q->param('taxon_name'));
                my ($oldg,$oldsg,$oldsp);
                my @typoResults = ();
                unless ($q->param("skip_typo_check")) {
                # give a free pass if the name is "plausible" because its
                #  parts all exist in the authorities table JA 21.7.08
                # disaster could ensue if the parts are actually typos,
                #  but let's cross our fingers
                # perhaps getTaxa could be adapted for this purpose, but
                #  it's a pretty simple piece of code
		    my $quoted1 = $dbh->quote($g);
		    my $quoted2 = $dbh->quote("$g %");
		    my $quoted3 = $dbh->quote("% ($sg) %");
		    my $quoted4 = $dbh->quote("% sp");
		    
                    my $sql = "SELECT taxon_name tn FROM authorities WHERE taxon_name=$quoted1 OR taxon_name LIKE $quoted2 OR taxon_name LIKE $quoted3 OR taxon_name LIKE $quoted4";
                    my @partials = @{$dbt->getData($sql)};
                    for my $p ( @partials )	{
                        if ( $p->{tn} eq $g )	{
                            $oldg++;
                        }
                        if ( $p->{tn} =~ /^$g / )	{
                            $oldg++;
                        }
                        if ( $p->{tn} =~ / \($sg\) / )	{
                            $oldsg++;
                        }
                        if ( $p->{tn} =~ / $sp$/ )	{
                            $oldsp++;
                        }
                    }

                    if ( $oldg == 0 || ( $sg && $oldsg == 0 ) || $oldsp == 0 )	{
                        $sql = "SELECT count(*) c FROM occurrences WHERE genus_name LIKE ".$dbh->quote($g)." AND taxon_no>0";
                        if ($sg) {
                            $sql .= " AND subgenus_name LIKE ".$dbh->quote($sg);
                        }
                        if ($sp) {
                            $sql .= " AND species_name LIKE ".$dbh->quote($sp);
                        }
                        my $exists_in_occ = ${$dbt->getData($sql)}[0]->{c};
                        unless ($exists_in_occ) {
                            my @results = keys %{PBDB::TypoChecker::taxonTypoCheck($dbt,$q->param('taxon_name'),"",1)};
                            my ($g,$sg,$sp) = PBDB::Taxon::splitTaxon($q->param('taxon_name'));
                            foreach my $typo (@results) {
                                my ($t_g,$t_sg,$t_sp) = PBDB::Taxon::splitTaxon($typo);
                            # if the genus exists, we only want typos including
                            # it JA 16.3.11
                                if ( $oldg && $g ne $t_g )	{
                                    next;
                                }
                                if ($sp && !$t_sp) {
                                    $typo .= " $sp";
                                }
                                push @typoResults, $typo;
                            }
                        }
                    }
                }

                if (@typoResults) {
                    $output .= "<div align=\"center\">\n";
		    $output .= "<p class=\"pageTitle\" style=\"margin-bottom: 0.5em;\">'<i>" . $q->param('taxon_name') . "</i>' was not found</p>\n<br>\n";
                    $output .= "<div class=\"displayPanel medium\" style=\"width: 36em; padding: 1em;\">\n";
                    $output .= "<p><div align=\"left\"><ul>";
                    my $none = "None of the above";
                    if ( $#typoResults == 0 )	{
                        $none = "Not the one above";
                    }
                    foreach my $name (@typoResults) {
                        my @full_rows = PBDB::TaxonInfo::getTaxa($dbt,{'taxon_name'=>$name},['*']);
                        if (@full_rows) {
                            foreach my $full_row (@full_rows) {
                                my ($name,$authority) = PBDB::Taxon::formatTaxon($dbt,$full_row,'return_array'=>1);
                                $output .= "<li>" . makeObAnchor("displayAuthorityForm", "taxon_no=$full_row->{taxon_no}", "$name") . " $authority</li>";
                            }
                        } else {
                            $output .= "<li>" . makeObAnchor("displayAuthorityForm", "taxon_name=$name", "$name") . "</li>";
                        }
                    }
                    # route them to a genus form instead if the genus doesn't
                    #   exist JA 24.10.11
                    if ( $oldg == 0 && $sp )	{
                        $output .= "<li>" . makeObAnchor("submitTaxonSearch", "goal=authority&taxon_name=$g&amp;skip_typo_check=1", "$none") . " - create a new record for this genus";
                    } else	{
                        my $localtaxon_name=uri_escape_utf8($q->param('taxon_name') // '');
                        $output .= "<li>" . makeObAnchor("submitTaxonSearch", "goal=authority&taxon_name=$localtaxon_name&amp;skip_typo_check=1", "$none") . " - create a new taxon record";
                    }
                    $output .= "</ul>";
                    my $localtaxon_name=uri_escape_utf8($q->param('taxon_name') // '');
                    $output .= "<div align=left class=small style=\"width: 500\">";
                    $output .= "<p>The taxon '" . $q->param('taxon_name') . "' doesn't exist in the database.  However, some approximate matches were found and are listed above.  If none of the names above match, please enter a new taxon record.";
                    $output .= "</div></p>";
                    $output .= "</div>";
                    $output .= "</div>";
                }
	    	else {
                    if (!$s->get('reference_no')) {
                        $s->enqueue_action('submitTaxonSearch', $q);
			$q->param('type' => 'select');
                        return displaySearchRefs($q, $s, $dbt, $hbo,"<center>Please choose a reference before adding a new taxon</center>",1);
                    }
                    $q->param('taxon_no'=> -1);
                    return PBDB::Taxon::displayAuthorityForm($dbt, $hbo, $s, $q); # $$$$ print
                }
            } else {
                $output .= "<div align=\"center\"><p class=\"pageTitle\">No taxonomic names found</p></div>";
            }
        } else {
            # Try to see if theres any near matches already existing in the DB
            my @typoResults = ();
            if ($q->param('taxon_name')) {
                @typoResults = PBDB::TypoChecker::typoCheck($dbt,'authorities','taxon_name','taxon_no,taxon_name,taxon_rank','',$q->param('taxon_name'),1);
            }

            if (@typoResults) {
                $output .= "<div align=\"center\">";
    		    $output .= "<p class=\"pageTitle\" style=\"margin-bottom: 0.5em;\">'<i>" . $q->param('taxon_name') . "</i>' was not found</p>\n<br>\n";
                $output .= "<div class=\"displayPanel medium\" style=\"width: 36em; padding: 1em;\">\n";
                $output .= "<div align=\"left\"><ul>";
                foreach my $row (@typoResults) {
                    my $full_row = PBDB::TaxonInfo::getTaxa($dbt,{'taxon_no'=>$row->{'taxon_no'}},['*']);
                    my ($name,$authority) = PBDB::Taxon::formatTaxon($dbt,$full_row,'return_array'=>1);
		            my $localtaxon_name = uri_escape_utf8($full_row->{taxon_name} // '');
                    $output .= "<li>" . makeObAnchor("$next_action", "goal=$goal&amp;taxon_name=$localtaxon_name&amp;taxon_no=$row->{taxon_no}", "$name") . "$authority</li>";
                }
                $output .= "</ul>";

                $output .= qq|<div align=left class="small">\n<p>|;
                if ( $#typoResults > 0 )	{
                    my $localtaxon_name=uri_escape_utf8($q->param('taxon_name') // '');
                    $output .= "The taxon '" . $q->param('taxon_name') . "' doesn't exist in the database.  However, some approximate matches were found and are listed above.  If none of them are what you're looking for, please " . makeObAnchor("displayAuthorityForm", "taxon_no=-1&taxon_name=$localtaxon_name", "enter a new authority record") . " first.";
                } else	{
                    my $localtaxon_name=uri_escape_utf8($q->param('taxon_name') // '');
                    $output .= "The taxon '" . $q->param('taxon_name') . "' doesn't exist in the database.  However, an approximate match was found and is listed above.  If it is not what you are looking for, please " . makeObAnchor("displayAuthorityForm", "taxon_no=-1&taxon_name=$localtaxon_name", "enter a new authority record") . " first.";
                }
                $output .= "</div></p>";
                $output .= "</div>";
                $output .= "</div>";
            } else {
                if ($q->param('taxon_name')) {
                    my $localtaxon_name=uri_escape_utf8($q->param('taxon_name') // '');
                    push my @errormessages , "The taxon '" . $q->param('taxon_name') . "' doesn't exist in the database.<br>Please " . makeObAnchor("submitTaxonSearch", "goal=authority&taxon_name=$localtaxon_name", "<b>enter</b>") . " an authority record for this taxon first.";
                    $output .= "<div align=\"center\" class=\"large\">".PBDB::Debug::printWarnings(\@errormessages)."</div>";
                } else {
                    $output .= "<div align=\"center\" class=\"large\">No taxonomic names were found that match the search criteria.</div>";
                }
            }
        }

	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
	return $output;
    # One match - good enough for most of these forms
    } elsif (scalar(@results) == 1 && $q->param('goal') eq 'authority') {
        $q->param("taxon_no"=>$results[0]->{'taxon_no'});
        $q->param('called_by'=> 'processTaxonSearch');
        return PBDB::Taxon::displayAuthorityForm($dbt, $hbo, $s, $q);	# $$$ print
    } elsif (scalar(@results) == 1 && $q->param('goal') eq 'cladogram') {
        $q->param("taxon_no"=>$results[0]->{'taxon_no'});
        return PBDB::Cladogram::displayCladogramChoiceForm($dbt,$q,$s,$hbo);
    } elsif (scalar(@results) == 1 && $q->param('goal') eq 'opinion') {
        $q->param("taxon_no"=>$results[0]->{'taxon_no'});
        return PBDB::Opinion::displayOpinionChoiceForm($q, $s, $dbt, $hbo);
    # } elsif (scalar(@results) == 1 && $q->param('goal') eq 'image') {
    #     $q->param('taxon_no'=>$results[0]->{'taxon_no'});
    #     Images::displayLoadImageForm($dbt,$q,$s); 
    } elsif (scalar(@results) == 1 && $q->param('goal') eq 'ecotaph') {
        $q->param('taxon_no'=>$results[0]->{'taxon_no'});
        return PBDB::EcologyEntry::populateEcologyForm($dbt, $hbo, $q, $s, $WRITE_URL);
    } elsif (scalar(@results) == 1 && $q->param('goal') eq 'ecovert') {
        $q->param('taxon_no'=>$results[0]->{'taxon_no'});
        return PBDB::EcologyEntry::populateEcologyForm($dbt, $hbo, $q, $s, $WRITE_URL);
	# We have more than one matches, or we have 1 match or more and we're adding an authority.
    # Present a list so the user can either pick the taxon,
    # or create a new taxon with the same name as an exisiting taxon
    } else	{
	$output = $hbo->stdIncludes($PAGE_TOP);
	$output .= "<div align=\"center\">\n";
        if ($q->param("taxon_name")) { 
	    $output .= "<p class=\"pageTitle\" style=\"margin-top: 1em;\">Which '<i>" . $q->param('taxon_name') . "</i>' do you mean?</p>\n<br>\n";
        } else {
	    if ( $s->isDBMember() )	{
		$output .= "<p class=\"pageTitle\">Select a taxon to edit</p>\n";
	    } else	{
		$output .= "<p class=\"pageTitle\">Taxonomic names from ".PBDB::Reference::formatShortRef($dbt,$q->numeric_param("reference_no"))."</p>\n";
	    }
        }
	
        # now create a table of choices
		$output .= "<div class=\"displayPanel medium\" style=\"width: 40em; padding: 1em; padding-right: 2em; margin-top: -1em;\">";
        $output .= "<div align=\"left\"><ul>\n";
        my $checked = (scalar(@results) == 1) ? "CHECKED" : "";
        foreach my $row (@results) {
            # Check the button if this is the first match, which forces
            #  users who want to create new taxa to check another button
            my ($name,$authority) = PBDB::Taxon::formatTaxon($dbt, $row,'return_array'=>1);
            if ( $s->isDBMember() )	{
                $output .= "<li>" . makeObAnchor("$next_action", "goal=$goal&amp;taxon_name=$taxon_name&amp;taxon_no=$row->{taxon_no}", "$name") . " $authority</li>\n";
            } else	{
                $output .= "<li>$name$authority</li>\n";
            }
        }

        # always give them an option to create a new taxon as well
        if ($q->param('goal') eq 'authority' && $q->param('taxon_name')) {
	    my $localtext;
            if ( scalar(@results) == 1 )	{
                $localtext = "No, not the one above ";
            } else	{
                $localtext = "None of the above ";
            }
            $output .= "<li>" . makeObAnchor("$next_action", "goal=$goal&amp;taxon_name=$taxon_name&amp;taxon_no=-1", "$localtext") . " - create a new taxon record</li>\n";
        }
        
		$output .= "</ul></div>";

        # we print out difference buttons for two cases:
        #  1: using a taxon name. give them an option to add a new taxon, so button is Submit
        #  2: this is from a reference_no. No option to add a new taxon, so button is Edit
        if ($q->param('goal') eq 'authority') {
            if ($q->param('taxon_name')) {
		$output .= "<p align=\"left\"><div class=\"verysmall\" style=\"margin-left: 2em; text-align: left;\">";
                $output .= "You have a choice because there may be multiple biological species<br>&nbsp;&nbsp;(e.g., a plant and an animal) with identical names.<br>\n";
		$output .= "Create a new taxon only if the old ones were named by different people in different papers.<br></div></p>\n";
            } else {
            }
        } else {
            $output .= "<p align=\"left\"><div class=\"verysmall\" style=\"margin-left: 2em; text-align: left;\">";
            $output .= "You have a choice because there may be multiple biological species<br>&nbsp;&nbsp;(e.g., a plant and an animal) with identical names.<br></div></p>\n";
        }
		$output .= "<p align=\"left\"><div class=\"verysmall\" style=\"margin-left: 2em; text-align: left;\">";
        if (!$q->param('reference_no')) {
		    $output .= "You may want to read the <a href=\"javascript:tipsPopup('/public/tips/taxonomy_FAQ.html')\">FAQ</a>.</div></p>\n";
        }
	
	$output .= "</div>\n</div>\n";
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
	
	$hbo->pageTitle('PBDB Taxon Results');
	
	return $output;
    }
}

##############
## Authority stuff

# startTaxonomy separated out into startAuthority and startOpinion 
# since they're really separate things but were incorrectly grouped
# together before.  For opinions, always pass the original combination and spelling number
# for authorities, just pass what the user types in
# PS 04/27/2004

# Called when the user clicks on the "Add/edit taxonomic name" or 
sub displayAuthorityTaxonSearchForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if ($q->param('use_reference') eq 'new') {
        $s->setReferenceNo(0);
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    my %vars = $q->Vars();
    $vars{'authorizer_me'} = $s->get('authorizer_reversed');

    $output .= PBDB::Person::makeAuthEntJavascript($dbt);

    $vars{'page_title'} = "Search for names to add or edit";
    $vars{'action'} = "submitTaxonSearch";
    $vars{'taxonomy_fields'} = "YES";
    $vars{'goal'} = "authority";

    $output .= $hbo->populateHTML('search_taxon_form', \%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Authority Search');
    
    return $output;
}

# rjp, 3/2004
#
# The form to edit an authority
sub displayAuthorityForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if ( $q->numeric_param('taxon_no') == -1) {
        if (!$s->get('reference_no')) {
            $s->enqueue_action('displayAuthorityForm');
	    $q->param('type' => 'select');
	    return displaySearchRefs($q, $s, $dbt, $hbo,"<center>You must choose a reference before adding a new taxon</center>" );
        }
    } 
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Taxon::displayAuthorityForm($dbt, $hbo, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Enter Authority');
    
    return $output;
}


sub submitAuthorityForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    unless ( $s && $s->{role} =~ qr{ ^ (?:authorizer|enterer) $ }xsi )
    {
	return menu($q, $s, $dbt, $hbo, "<span style=\"color: red\">Record not saved. You do not have authorization to edit taxonomy records.</span>");
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Taxon::submitAuthorityForm($dbt,$hbo, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Authority Saved');
    
    return $output;
}

# sub displayClassificationTableForm {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	if (!$s->isDBMember()) {
# 		login( "Please log in first.");
# 		return;
# 	} 
#     if (!$s->get('reference_no')) {
#         $s->enqueue_action('displayClassificationTableForm');
# 		displaySearchRefs($q, $s, $dbt, $hbo,"You must choose a reference before adding new taxa" );
# 		return;
# 	}
#     $output .= $hbo->stdIncludes($PAGE_TOP);
# 	PBDB::FossilRecord::displayClassificationTableForm($dbt, $hbo, $s, $q);	
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub displayClassificationUploadForm {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	if (!$s->isDBMember()) {
# 		login( "Please log in first.");
# 		return;
# 	} 
#     if (!$s->get('reference_no')) {
#         $s->enqueue_action('displayClassificationUploadForm');
# 		displaySearchRefs($q, $s, $dbt, $hbo,"You must choose a reference before adding new taxa" );
# 		return;
# 	}
#     $output .= $hbo->stdIncludes($PAGE_TOP);
# 	PBDB::FossilRecord::displayClassificationUploadForm($dbt, $hbo, $s, $q);	
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);
# }


# sub submitClassificationTableForm {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	if (!$s->isDBMember()) {
# 		login( "Please log in first.");
# 		return;
# 	} 
#     $output .= $hbo->stdIncludes($PAGE_TOP);
# 	PBDB::FossilRecord::submitClassificationTableForm($dbt,$hbo, $s, $q);
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub submitClassificationUploadForm {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	if (!$s->isDBMember()) {
# 		login( "Please log in first.");
# 		return;
# 	} 
#     $output .= $hbo->stdIncludes($PAGE_TOP);
# 	PBDB::FossilRecord::submitClassificationUploadForm($dbt,$hbo, $s, $q);
#     $output .= $hbo->stdIncludes($PAGE_BOTTOM);
# }

## END Authority stuff
##############

##############
## Opinion stuff

# "Add/edit taxonomic opinion" link on the menu page. 
# Step 1 in our opinion editing process
sub displayOpinionSearchForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if ($q->param('use_reference') eq 'new') {
        $s->setReferenceNo(0);
    }

    my $output = $hbo->stdIncludes($PAGE_TOP);
    my %vars = $q->Vars();
    $vars{'authorizer_me'} = $s->get('authorizer_reversed');
    $output .= PBDB::Person::makeAuthEntJavascript($dbt);

    $vars{'page_title'} = "Search for opinions to add or edit";
    $vars{'action'} = "submitOpinionSearch";
    $vars{'taxonomy_fields'} = "YES";

    $output .= $hbo->populateHTML('search_taxon_form', \%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Opinion Search');
    
    return $output;
}

# PS 01/24/2004
# Changed from displayOpinionList to just be a stub for function in Opinion module
# Step 2 in our opinion editing process. now that we know the taxon, select an opinion
sub displayOpinionChoiceForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if ($q->param('use_reference') eq 'new') {
        $s->setReferenceNo(0);
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Opinion::displayOpinionChoiceForm($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Opinion Choice');
    
    return $output;
}

sub reviewOpinionsForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
	# login( "Please log in first.");
	# return;
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Opinion::reviewOpinionsForm($dbt,$hbo,$s,$q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Review Opinions');
    
    return $output;
}

sub reviewOpinions	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if (!$s->isDBMember()) {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The page was generated anyway, and sent as the redirect body.]
	return redirect '/login?reason=login', 303;
	# login( "Please log in first.");
	# return;
    }

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Opinion::reviewOpinions($dbt,$hbo,$s,$q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Review Opinions');
    
    return $output;
}

# rjp, 3/2004
#
# Displays a form for users to add/enter opinions about a taxon.
# It grabs the taxon_no and opinion_no from the CGI object ($q).
sub displayOpinionForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if ($q->numeric_param('opinion_no') != -1 && $q->param("opinion_no") !~ /^\d+$/) {
	my $output = $hbo->stdIncludes( $PAGE_TOP );
	$output .= menu($q, $s, $dbt, $hbo, "<center>You must specify an opinion number</center>");
	$output .= $hbo->stdIncludes( $PAGE_BOTTOM );
	
	return $output;
    }
    
    if ($q->numeric_param('opinion_no') == -1) {
        if (!$s->get('reference_no') || $q->param('use_reference') eq 'new') {
            # Set this to prevent endless loop
            $q->param('use_reference'=>'');
	    $q->param('type' => 'select');
            $s->enqueue_action('displayOpinionForm', $q); 
            return displaySearchRefs($q, $s, $dbt, $hbo,"<center>You must choose a reference before adding a new opinion</center>");
        }
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Opinion::displayOpinionForm($dbt, $hbo, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Enter Opinion');
    
    return $output;
}

sub submitOpinionForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    unless ( $s && $s->{role} =~ qr{ ^ (?:authorizer|enterer) $ }xsi )
    {
	return menu($q, $s, $dbt, $hbo, "<span style=\"color: red\">Record not saved. You do not have authorization to edit opinion records.</span>");
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Opinion::submitOpinionForm($dbt,$hbo, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Opinion Saved');
    
    return $output;
}

sub submitTypeTaxonSelect {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Taxon::submitTypeTaxonSelect($dbt, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Taxon Saved');
    
    return $output;
}

sub badNameForm	{
    
    my ($q, $s, $dbt, $hbo, $error) = @_;
    
    my %vars;
    # $vars{'error'} = $_[0];
    if ( $error )	{
	$vars{'error'} = '<p class="small" style="margin-left: 1em; margin-bottom: 1.5em; margin-top: 1em; text-indent: -1em;">' . $error . ". Please try again.</p>\n\n";
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('bad_name_form', \%vars);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub badNames	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Opinion::badNames($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

## END Opinion stuff
##############

##############
## Editing list stuff
sub displayPermissionListForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Permissions::displayPermissionListForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Permission List');
    
    return $output;
}

sub submitPermissionList {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Permissions::submitPermissionList($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Permission List Saved');
    
    return $output;
} 

sub submitHeir {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Permissions::submitHeir($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Heir Saved');
    
    return $output;
} 

##############
## Occurrence misspelling stuff

sub searchOccurrenceMisspellingForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: occurrences are
    # reidentified, reclassified, and corrected in the collections app, so this redirects
    # to its occurrence mode (see occs_app_url below).]
    
    return redirect occs_app_url($q), 303;
}


sub occurrenceMisspellingForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::TypoChecker::occurrenceMisspellingForm ($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Occurrence Misspelling');
    
    return $output;
}

sub submitOccurrenceMisspelling {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::TypoChecker::submitOccurrenceMisspelling($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Occurrence Saved');
    
    return $output;
}

## END occurrence misspelling stuff
##############

##############
## Reclassify stuff

sub startStartReclassifyOccurrences {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: occurrences are
    # reidentified, reclassified, and corrected in the collections app, so this redirects
    # to its occurrence mode (see occs_app_url below).]
    
    return redirect occs_app_url($q), 303;
}


sub startDisplayOccurrenceReclassify	{
    
    my ($q, $s, $dbt, $hbo, $colls) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Reclassify::displayOccurrenceReclassify($q, $s, $dbt, $hbo, $colls);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub startProcessReclassifyForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Reclassify::processReclassifyForm($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

## END Reclassify stuff
##############

##############
## Taxon Info Stuff


# sub downloadOSA {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     print $hbo->stdIncludes( $PAGE_TOP );
#     PBDB::OSA();
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

sub beginTaxonInfo{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= PBDB::TaxonInfo::searchForm($hbo, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Taxon Search');
    
    return $output;
}

sub checkTaxonInfo {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);
    my $output =  $hbo->stdIncludes($PAGE_TOP);
    
    if ( $q->param('match') eq "all" )	{
        $q->param('taxa' => @{PBDB::TaxonInfo::getMatchingSubtaxa($dbt,$q,$s,$hbo)} );
        if ( ! $q->param('taxa') )	{
            $output .= PBDB::TaxonInfo::searchForm($hbo,$q,1);
        } else	{
            $output .= PBDB::TaxonInfo::checkTaxonInfo($q, $s, $dbt, $hbo);
        }
    } elsif ( $q->param('match') eq "random" )	{
        # infinite loops are bad
        $output .= PBDB::TaxonInfo::getMatchingSubtaxa($dbt,$q,$s,$hbo);
        $q->param('match' => '');
	$output .= PBDB::TaxonInfo::checkTaxonInfo($q, $s, $dbt, $hbo);
    } else {
	$output .= PBDB::TaxonInfo::checkTaxonInfo($q, $s, $dbt, $hbo);
    }
    
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Taxon');
    
    return $output;
}

sub displayTaxonInfoResults {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= PBDB::TaxonInfo::displayTaxonInfoResults($dbt,$s,$q,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Taxon Detail');
    
    return $output;
}

# JA 3.11.09
sub basicTaxonInfo	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $result = PBDB::TaxonInfo::basicTaxonInfo($q,$s,$dbt,$hbo);
    
    if ( $result =~ /^\d+$/ )
    {
	# [Changed by Claude under the guidance of Michael McClennen: return after
	# redirecting. The taxon number was sent as the body of the redirect, in a page.]
	return redirect "/classic/basicTaxonInfo?rdr=1&taxon_no=$result", 303;
    }
    
    else
    {
	my $output = $hbo->stdIncludes( $PAGE_TOP );
	$output .= $result;
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
	
	$hbo->pageTitle('PBDB Taxon');
	
	return $output;
    }
}

## END Taxon Info Stuff
##############


sub displayTimescale {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output =  $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Timescales::displayTimescale($dbt, $hbo, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Timescale');
    
    return $output;
}



##############
## Ecology stuff
sub startStartEcologyTaphonomySearch{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $goal='ecotaph';
    my $page_title ='<center>Search for the taxon you want to describe</center>';

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('search_taxon_form',[$page_title,'submitTaxonSearch',$goal],['page_title','action','goal']);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Ecology/Taphonomy Search');
    
    return $output;
}

sub startStartEcologyVertebrateSearch{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $goal='ecovert';
    my $page_title ='<center>Search for the taxon you want to describe</center>';
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('search_taxon_form',[$page_title,'submitTaxonSearch',$goal],['page_title','action','goal']);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Ecology/Taphonomy Search');

    return $output;
}

sub startPopulateEcologyForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::EcologyEntry::populateEcologyForm($dbt, $hbo, $q, $s, $WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Enter Ecology/Taphonomy');
    
    return $output;
}
sub startProcessEcologyForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::EcologyEntry::processEcologyForm($dbt, $q, $s, $WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Ecology/Taphonomy Saved');
    
    return $output;
}

## END Ecology stuff
##############

##############
## Specimen measurement stuff
sub displaySpecimenSearchForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    
    if (!$s->get('reference_no'))	{
	$s->enqueue_action('displaySpecimenSearchForm');
	$q->param('type' => 'select');
	return displaySearchRefs($q, $s, $dbt, $hbo,"<center>You must choose a reference before adding measurements</center>" );
    }

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('search_specimen_form',[],[]);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Specimen Search');
    
    return $output;
}

sub submitSpecimenSearch{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::MeasurementEntry::submitSpecimenSearch($dbt,$hbo,$q,$s,$WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Specimen Results');
    
    return $output;
}

sub displaySpecimenList {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::MeasurementEntry::displaySpecimenList($dbt,$hbo,$q,$s,$WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Specimen Results');
    
    return $output;
}

sub populateMeasurementForm{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output .= $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::MeasurementEntry::populateMeasurementForm($dbt,$hbo,$q,$s,$WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitleDefault('PBDB Enter Measurements');
    
    return $output;
}

sub processMeasurementForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::MeasurementEntry::processMeasurementForm($dbt,$hbo,$q,$s,$WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Measurements Saved');
    
    return $output;
}

sub deleteSpecimen {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $err_msg = PBDB::MeasurementEntry::deleteSpecimen($dbt, $hbo, $q, $s);
    if ( $err_msg )
    {
	$s->{error_msg} = $err_msg;
    }
    
    my $output .= $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::MeasurementEntry::displaySpecimenList($dbt,$hbo,$q,$s,$WRITE_URL);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Delete Specimen');
    
    return $output;
}

## END Specimen measurement stuff
##############



##############
## Strata stuff
sub displayStrata {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Strata::displayStrata($q,$s,$dbt,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Strata Results');
    
    return $output;
}

sub displaySearchStrataForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Strata::displaySearchStrataForm($q,$s,$dbt,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Strata Search');
    
    return $output;
}  

sub displaySearchStrataResults{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Strata::displaySearchStrataResults($q,$s,$dbt,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

## END Strata stuff
##############

##############
## Nexus file stuff

sub uploadNexusFile {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::NexusfileWeb::displayUploadPage($dbt, $hbo, $q, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Upload Nexus File');
    
    return $output;
}


sub processNexusUpload {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    ouch(400, "This function is temporarily disabled");
    # PBDB::NexusfileWeb::processUpload($dbt, $hbo, $q, $s);
}


sub editNexusFile {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::NexusfileWeb::editFile($dbt, $hbo, $q, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Edit Nexus File');
    
    return $output;
}


sub updateNexusFile {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::NexusfileWeb::processEdit($dbt, $hbo, $q, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Nexus File Saved');
    
    return $output;
}


sub viewNexusFile {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::NexusfileWeb::viewFile($dbt, $hbo, $q, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Nexus File');
    
    return $output;
}


sub nexusFileSearch {
    
    my ($q, $s, $dbt, $hbo) = @_;
     
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::NexusfileWeb::displaySearchPage($dbt, $hbo, $q, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Nexus File Search');
    
    return $output;
}


sub processNexusSearch {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::NexusfileWeb::processSearch($dbt, $hbo, $q, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Nexus File Results');
    
    return $output;
}


sub getNexusFile {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return PBDB::NexusfileWeb::sendFile($dbt, $q, $s);
}


## END Nexus file stuff
##############

##############
## PrintHierarchy stuff
sub classificationForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();
    logRequest($s,$q);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::PrintHierarchy::classificationForm($hbo, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Taxonomy Search');
    
    return $output;
}

sub classify	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::PrintHierarchy::classify($dbt, $hbo, $s, $q);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Taxonomy Results');
    
    return $output;
}

## END PrintHierarchy stuff
##############

##############
## SanityCheck stuff
sub displaySanityForm	{
    
    my ($q, $s, $dbt, $hbo, $error_message) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('sanity_check_form',$error_message);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Sanity Check');
    
    return $output;
}

sub startProcessSanityCheck	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();
    logRequest($s,$q);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= SanityCheck::processSanityCheck($q, $dbt, $hbo, $s);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Sanity Check Results');
    
    return $output;
}

## END SanityCheck stuff
##############

sub displayOccurrenceAddEdit {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # Have to be logged in
    
    if (!$s->isDBMember()) {
	return login( "Please log in first.",'displayOccurrenceAddEdit');
    }
    
    # A selected reference is required
    
    if (! $s->get('reference_no')) {
	$s->enqueue_action('displayOccurrenceAddEdit', $q);
	$q->param('type' => 'select');
	return displaySearchRefs($q, $s, $dbt, $hbo,"<center>Please select a reference first</center>"); 
    } 
    
    # Unless a collection no is passed in, search for one
    
    unless ( $q->param("collection_no") )
    { 
	$q->param('type'=>'edit_occurrence');
	return displaySearchColls($q, $s, $dbt, $hbo);
    }
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= PBDB::OccurrenceEntry::displayOccurrenceAddEdit($q, $s, $dbt, $hbo);    
    $output .= $hbo->stdIncludes( $PAGE_BOTTOM );
    
    $hbo->pageTitleDefault('PBDB Enter Occurrences');
    
    return $output;
}


sub displayOccurrenceListForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    if (!$s->isDBMember()) {
	return login( "Please log in first." );
    }

    if (! $s->get('reference_no')) {
	$s->enqueue_action('displayOccurrenceListForm');
	$q->param('type' => 'select');
	return displaySearchRefs($q, $s, $dbt, $hbo,"<center>Please select a reference first</center>"); 
    }
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::OccurrenceEntry::displayOccurrenceListForm($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Enter Occurrence List');
    
    return $output;
}


 #  3.* System processes new reference if user entered one.  System
#       displays search occurrences and search collections forms
#     * User searches for a collection in order to work with
#       occurrences from that collection
#     OR
#     * User searches for genus names of occurrences to work with

sub displayReIDCollsAndOccsSearchForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    # [Changed by Claude under the guidance of Michael McClennen: occurrences are
    # reidentified, reclassified, and corrected in the collections app, so this redirects
    # to its occurrence mode (see occs_app_url below).]
    
    return redirect occs_app_url($q), 303;
}


# occs_app_url ( q )
# 
# Return the URL of the occurrence mode of the collections app: for the collection given
# by 'collection_no' if it is a single number, otherwise for searching for collections.
# [Added by Claude under the guidance of Michael McClennen]

sub occs_app_url {
    
    my ($q) = @_;
    
    my ($collection_no) = ($q->param('collection_no') // '') =~ /^\s*(\d+)\s*$/;
    
    return $collection_no && $collection_no > 0 ? "/app/collections#occs=$collection_no"
						: "/app/collections#occs";
}


sub displayOccsForReID {
    
    my ($q, $s, $dbt, $hbo, $collNos) = @_;
    
    # make sure they've selected a reference
    # (the only way to get here without a reference is by doing 
    # a coll search right after logging in).
    
    unless( $s->get("reference_no") )
    {
	$s->enqueue_action('displayOccsForReID', $q);
	$q->param('type' => 'select');
	return displaySearchRefs($q, $s, $dbt, $hbo);	
    }
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= PBDB::OccurrenceEntry::displayOccsForReID($q, $s, $dbt, $hbo, $collNos);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    $hbo->pageTitle('PBDB Occurrences For Reidentification');
    
    return $output;
}


# This action is called as the submit action from three different forms:
# - the OccurrenceAddEdit form
# - the OccurrenceListForm
# - the OccsForReID form

sub processEditOccurrences {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $dbh = $dbt->dbh;
    
    if (!$s->isDBMember()) {
	return login( "Please log in first." );
    }
    
    unless ( $q->param('check_status') eq 'done' )
    {
	my $output = $hbo->stdIncludes($PAGE_TOP);
	$output .= "<center><p>Something went wrong, and the database could not be updated.  Please notify the database administrator.</p></center>\n<br>\n";
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
	return $output;
    }
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    $output .= PBDB::OccurrenceEntry::processEditOccurrences($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes( $PAGE_BOTTOM );
    
    $hbo->pageTitle('PBDB Occurrences Saved');
    
    return $output;
}


# ------------------------ #
# Person pages
# ------------------------ #

# sub personForm	{
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	return if PBDB::PBDBUtil::checkForBot();
# 	logRequest($s,$q);
# 	PBDB::Person::personForm($dbt,$hbo,$s,$q);
# }

# sub addPerson	{
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	return if PBDB::PBDBUtil::checkForBot();
# 	logRequest($s,$q);
# 	PBDB::Person::addPerson($dbt,$hbo,$s,$q);
# }

# sub editPerson	{
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
# 	return if PBDB::PBDBUtil::checkForBot();
# 	logRequest($s,$q);
# 	PBDB::Person::editPerson($dbt,$hbo,$s,$q);
# }

# sub showEnterers {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
#     print $hbo->stdIncludes($PAGE_TOP);
#     print PBDB::Person::showEnterers($dbt,$IS_FOSSIL_RECORD);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub showAuthorizers {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
#     print $hbo->stdIncludes($PAGE_TOP);
#     print PBDB::Person::showAuthorizers($dbt,$IS_FOSSIL_RECORD);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub showFeaturedAuthorizers {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
#     print $hbo->stdIncludes($PAGE_TOP);
#     print PBDB::Person::showFeaturedAuthorizers($dbt,$IS_FOSSIL_RECORD);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub showInstitutions {
    
#     my ($q, $s, $dbt, $hbo) = @_;
    
#     logRequest($s,$q);
#     print $hbo->stdIncludes($PAGE_TOP);
#     print PBDB::Person::showInstitutions($dbt,$IS_FOSSIL_RECORD);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

sub publications	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Person::publications($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    return $output;
}

sub publicationForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Person::publicationForm($q,$dbt,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    return $output;
}

sub editPublication	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    logRequest($s,$q);
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Person::editPublication($q,$dbt);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    return $output;
}


# ------------------------ #
# Confidence Intervals JSM #
# ------------------------ #

# sub displaySearchSectionResults{
#     return if PBDB::PBDBUtil::checkForBot();
#     require Confidence;
#     logRequest($s,$q);
#     print $hbo->stdIncludes($PAGE_TOP);
#     Confidence::displaySearchSectionResults($q, $s, $dbt,$hbo);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub displaySearchSectionForm{
#     require Confidence;
#     print $hbo->stdIncludes($PAGE_TOP);
#     Confidence::displaySearchSectionForm($q, $s, $dbt,$hbo);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub displayTaxaIntervalsForm{
#     require Confidence;
#     print $hbo->stdIncludes($PAGE_TOP);
#     Confidence::displayTaxaIntervalsForm($q, $s, $dbt,$hbo);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub displayTaxaIntervalsResults{
#     return if PBDB::PBDBUtil::checkForBot();
#     require Confidence;
#     logRequest($s,$q);
#     print $hbo->stdIncludes($PAGE_TOP);
#     Confidence::displayTaxaIntervalsResults($q, $s, $dbt,$hbo);
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

# sub buildListForm {
#     return if PBDB::PBDBUtil::checkForBot();
#     require Confidence;
#     print $hbo->stdIncludes($PAGE_TOP);
#     Confidence::buildList($q, $s, $dbt,$hbo,{});
#     print $hbo->stdIncludes($PAGE_BOTTOM);
# }

sub displayStratTaxaForm{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Confidence::displayStratTaxa($q, $s, $dbt);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub showOptionsForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Confidence::optionsForm($q, $s, $dbt);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub calculateTaxaInterval {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();

    logRequest($s,$q);

    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Confidence::calculateTaxaInterval($q, $s, $dbt);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub calculateStratInterval {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    return if PBDB::PBDBUtil::checkForBot();
    
    logRequest($s,$q);

    my $output= $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Confidence::calculateStratInterval($q, $s, $dbt);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

## Cladogram stuff

sub displayCladeSearchForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= $hbo->populateHTML('search_clade_form');
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;

	#print $hbo->stdIncludes($PAGE_TOP);
    #PBDB::Cladogram::displayCladeSearchForm($dbt,$q,$s,$hbo);
	#print $hbo->stdIncludes($PAGE_BOTTOM);
}
#sub processCladeSearch	{
#	print $hbo->stdIncludes($PAGE_TOP);
#    PBDB::Cladogram::processCladeSearch($dbt,$q,$s,$hbo);
#	print $hbo->stdIncludes($PAGE_BOTTOM);
#}
sub displayCladogramChoiceForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Cladogram::displayCladogramChoiceForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub displayCladogramForm	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Cladogram::displayCladogramForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    return $output;
}

sub submitCladogramForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Cladogram::submitCladogramForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub drawCladogram	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    my $cladogram_no = $q->numeric_param('cladogram_no');
    my $force_redraw = $q->param('force_redraw');
    my ($pngname, $caption, $taxon_name) = PBDB::Cladogram::drawCladogram($dbt,$cladogram_no,$force_redraw);
    if ($pngname) {
        $output .= qq|<div align="center"><h3>$taxon_name</h3>|;
        $output .= qq|<img src="/public/cladograms/$pngname"><br>$caption|;
        $output .= qq|</div>|;
    }
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

# JA 17.1.10
sub displayReviewForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Review::displayReviewForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub processReviewForm {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Review::processReviewForm($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub listReviews	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Review::listReviews($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

sub showReview	{
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Review::showReview($dbt,$q,$s,$hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);

    return $output;
}

# Displays taxonomic opinions and names associated with a reference_no
# PS 10/25/2004
sub displayTaxonomicNamesAndOpinions {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes( $PAGE_TOP );
    my $ref = PBDB::Reference->new($dbt,$q->numeric_param('reference_no'));
    if ($ref) {
        $q->param('goal'=>'authority');
        if ( $q->param('display') ne "opinions" )	{
            $output .= processTaxonSearch($q, $s, $dbt, $hbo);
        }
        elsif ( $q->param('display') ne "authorities" )	{
            $output .= PBDB::Opinion::displayOpinionChoiceForm($q, $s, $dbt, $hbo);
        }
    } else {
        $output .=  "<div align=\"center\">".PBDB::Debug::printErrors(["No valid reference supplied"])."</div>";
    }
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    return $output;
}



sub logRequest {
    
    my ($q, $s, $dbt, $hbo) = @_;

    return;
}

#     # my ($s,$q) = @_;
    
#     if ( $HOST_URL !~ /paleobackup\.nceas\.ucsb\.edu/ && $HOST_URL !~ /paleodb\.org/ )  {
#         return;
#     }
#     my $status = open LOG, ">>/var/log/apache2/request_log";
#     if (!$status) {
#         $status = open LOG, ">>/var/log/httpd/request_log";
#     }
#     if (!$status) {
#         carp "Could not open request_log";
#     } else {
#         my $date = now();

#         my $ip = $ENV{'REMOTE_ADDR'};
#         $ip ||= 'localhost';

#         my $user = $s->get('enterer');
#         if (!$user) { $user = 'Guest'; }

#         my $postdata = "";
#         my @fields = $q->param();
#         foreach my $field (@fields) {
#             my @values = $q->param($field);
#             foreach my $value (@values) {
#                 if ($value !~ /^$/) {
#                     # Escape these to make it easier to parse later
#                     $value =~ s/&/\\A/g;
#                     $value =~ s/\\/\\\\/g;
#                     $postdata .= "$field=$value&";
#                 }
#             }
#         } 
#         $postdata =~ s/&$//;
#         $postdata =~ s/[\n\r\t]/ /g;

#         # make the file "hot" to ensure that the buffer is flushed properly.
#         # see http://perl.plover.com/FAQs/Buffering.html for more info on this.
#         my $ofh = select LOG;
#         $| = 1;
#         select $ofh;

#         my $line = "$ip\t$date\t$user\t$postdata\n";
#         print LOG $line;
#     }
# }

# These next functin simply provide simple links to all of our taxon/collection pages
# so they can be indexed by search engines
sub listCollections {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes ($PAGE_TOP);
    my $sql = "SELECT MAX(collection_no) max_id FROM collections";
    my $page = int($q->param("page"));

    my $max_id = ${$dbt->getData($sql)}[0]->{'max_id'};
   
    for(my $i=0;$i*200 < $max_id;$i++) {
        if ($page == $i) {
            $output .= "$i ";
        } else {
            $output .= makeObAnchor("listCollections", "page=$i", "$i");
        }
    }
    $output .= "<BR><BR>";
    my $start = $page*200;
    for (my $i=$start; $i<$start+200 && $i <= $max_id;$i++) {
        $output .= makeObAnchor("basicCollectionSearch", "collection_no=$i", "$i");
    }

    $output .= $hbo->stdIncludes ($PAGE_BOTTOM);
    return $output;
}

sub listTaxa {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes ($PAGE_TOP);
    
    my $sql = "SELECT MAX(taxon_no) max_id FROM authorities";
    my $page = int($q->param("page"));

    my $max_id = ${$dbt->getData($sql)}[0]->{'max_id'};
   
    for(my $i=0;$i*200 < $max_id;$i++) {
        if ($page == $i) {
            $output .= "$i ";
        } else {
            $output .= makeObAnchor("listCollections", "page=$i", "$i");
        }
    }
    $output .= "<BR><BR>";
    my $start = $page*200;
    for (my $i=$start; $i<$start+200 && $i <= $max_id;$i++) {
        $output .= makeObAnchor("basicTaxonInfo", "taxon_no=$i", "$i");
    }

    $output .= $hbo->stdIncludes ($PAGE_BOTTOM);
    return $output;
}


sub showArchive {

    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = $hbo->stdIncludes($PAGE_TOP);
    $output .= PBDB::Archive::showArchive($q, $s, $dbt, $hbo);
    $output .= $hbo->stdIncludes($PAGE_BOTTOM);
    
    return $output;
}


sub requestDOI {

    my ($q, $s, $dbt, $hbo) = @_;
    
    my $output = PBDB::Archive::requestDOI($q, $s, $dbt, $hbo);
    
    return $output;
}


sub emailList {
    
    my ($q, $s, $dbt, $hbo) = @_;
    
    unless ( $s->isSuperUser )
    {
	ouch("401", "You are not authorized to retrieve that information");
    }
    
    my $list_title = '';
    my $prefix = '';
    my $filter = '1=1';
    
    my $status_filter = $q->param('status') || 'active';
    
    if ( $status_filter eq 'active' )
    {
	$filter = "u.contributor_status='active'";
    }
    
    elsif ( $status_filter eq 'inactive' )
    {
	$filter = "u.contributor_status!='active'";
	$prefix = "Inactive ";
    }
    
    elsif ( $status_filter eq 'all' )
    {
	$prefix = "Active and inactive ";
    }
    
    else
    {
	ouch("400", "Invalid value '$status_filter' for parameter 'status'");
    }
    
    my $role_filter = $q->param('role') || 'all';
    
    if ( $role_filter eq 'contributor' )
    {
	$list_title = $prefix ? "$prefix database contributors" : "Database contributors";
	$filter .= " and u.role not in ('guest')";
    }
    
    elsif ( $role_filter eq 'guest' )
    {
	$list_title = $prefix ? "$prefix database guests" : "Database guests";
	$filter .= " and u.role in ('guest')";
    }
    
    elsif ( $role_filter eq 'all' )
    {
	$list_title = $prefix ? "$prefix database contributors and guests" :
	    "Database contributors and guests";
    }
    
    else
    {
	ouch("400", "Invalid value '$role_filter' for parameter 'role'");
    }
    
    
    if ( my $last_login = $q->param('last_login') )
    {
	if ( $last_login =~ /^\d+$/ )
	{
	    my $days = $last_login * 31;
	    $list_title .= " who have logged in within the past $last_login months";
	    $filter .= " and datediff(curdate(), u.last_login) <= '$days'";
	}
	
	else
	{
	    ouch("400", "Invalid value '$last_login' for parameter 'last_login'");
	}
    }
    
    my $format = $q->param('format') || 'text';
    
    my $dbh = $dbt->dbh;
    
    if ( $format eq 'text' )
    {
	my $sql = "SELECT real_name, email
		   FROM pbdb_wing.users as u WHERE $filter";
	
	my $result = $dbh->selectall_arrayref($sql, { Slice => { } });
	
	my $output = $hbo->stdIncludes($PAGE_TOP);
	
	$output .= "<div style=\"margin-left: 30px\">\n";
	
	$output .= "<p class=\"heading1\">$list_title</p>\n\n<p>";
	
	if ( ref $result eq 'ARRAY' && @$result )
	{
	    foreach my $row ( @$result )
	    {
		my $name = $row->{real_name};
		my $email = $row->{email};
		
		$output .= encode_entities("$name <$email>, ");
	    }
	}
	
	else
	{
	    $output .= "No matching users were found";
	}
	
	$output .= "</p>\n\n</div>\n\n";
	
	$output .= $hbo->stdIncludes($PAGE_BOTTOM);
	
	$hbo->pageTitle('PBDB Email List');
	
	return $output;
    }
    
    elsif ( $format eq 'csv' )
    {
	my $sql = "SELECT u.real_name, u.email, u.role, u.person_no, u.admin,
			  u.institution, u.country, u.authorizer_no, p.real_name as authorizer, 
			  u.contributor_status as status, date(u.last_login) as last_login
		   FROM pbdb_wing.users as u 
			left join pbdb_wing.users as p on p.person_no = u.authorizer_no
		   WHERE $filter";
	
	my $result = $dbh->selectall_arrayref($sql, { Slice => { } });
	
	unless ( ref $result eq 'ARRAY' && @$result )
	{
	    ouch(400, "No results were found");
	}
	
	$q->param('output_format', 'csv');
	
	my $output = qq{"Name","Email","Role","PBDB number","PBDB authorizer",} .
	    qq{"Country","Institution","Last login","$list_title"\n};
	
	foreach my $row ( @$result )
	{
	    my $name = $row->{real_name} || '';
	    my $email = $row->{email} || '';
	    my $role = $row->{role} || '';
	    my $status = $row->{status} || '';
	    my $person_no = $row->{person_no} || '';
	    my $authorizer = $row->{authorizer} || '';
	    my $institution = $row->{institution} || '';
	    my $country = $row->{country} || '';
	    my $last_login = $row->{last_login} || '';
	    
	    $name =~ s{(['"])}{\\$1}g;
	    $email =~ s{(['"])}{\\$1}g;
	    
	    if ( $row->{admin} )
	    {
		$role .= "/administrator";
	    }
	    
	    if ( $status_filter ne 'active' )
	    {
		$role .= " ($status)";
	    }
	    
	    $authorizer = '' if $row->{authorizer_no} eq $row->{person_no};
	    
	    $output .= qq{"$name","$email","$role","$person_no","$authorizer",} .
		qq{"$country","$institution","$last_login"\n};
	}
	
	return $output;
    }
    
    else
    {
	ouch(400, "Invalid format '$format'");
    }
}


package PBDB::Request;

use URI::Escape;
use ExternalIdent qw(%IDRE);

our %IDTYPE = ( collection_no => $IDRE{COL},
		occurrence_no => $IDRE{OCC},
		reidentification_no => $IDRE{REI},
		specimen_no => $IDRE{SPM},
		measurement_no => $IDRE{MEA},
		taxon_no => $IDRE{TID},
		opinion_no => $IDRE{OPN},
		reference_no => $IDRE{REF},
		interval_no => $IDRE{INT},
		scale_no => $IDRE{TSC},
		person_no => $IDRE{PRS},
		authorizer_no => $IDRE{PRS},
		enterer_no => $IDRE{PRS},
		modifier_no => $IDRE{PRS} );


sub new {

    my ($class, $request_method, $params_ref, $uri, $cookies) = @_;
    
    my ($path, $query_string) = split qr{\?}, $uri;
    
    my $request = { params => $params_ref,
		    path => $path,
		    cookies => $cookies,
		    request_method => $request_method,
		    query_string => $query_string };
    
    if ( ref $params_ref eq 'HASH' )
    {
	foreach my $k ( keys $params_ref->%* )
	{
	    # [Changed by Claude under the guidance of Michael McClennen: the prefix of the
	    # identifier, if any, is kept (see id_prefix below).]
	    
	    if ( $IDTYPE{$k} && $params_ref->{$k} =~ $IDTYPE{$k} )
	    {
		$request->{id_prefix}{$k} = lc $1 if $1;
		$params_ref->{$k} = $2;
	    }
	}
    }
    
    return bless $request;
}


sub reset_params {
    
    my ($request, $params_ref) = @_;
    
    return unless ref $params_ref eq 'HASH';
    
    $request->{params} = $params_ref;
    # [Added by Claude under the guidance of Michael McClennen]
    $request->{id_prefix} = { };
    
    my $action = $params_ref->{a} || $params_ref->{action};
    
    $request->{path} = "/classic/$action";
    
    my $query_string = '';
    
    foreach my $key ( keys %$params_ref )
    {
	my $value = $params_ref->{$key} || '';
	
	$query_string .= '&' if $query_string;
	$query_string .= "$key=";
	$query_string .= uri_escape_utf8($value // '');
    }
    
    $request->{query_string} = $query_string;
    
    return $params_ref->{a} || $params_ref->{action} || 'menu';
}


sub param {
    
    my ($request, $name, @values) = @_;
    
    if ( @values )
    {
	if ( @values > 1 )
	{
	    $request->{params}{$name} = \@values;
	    return @values;
	}
	else
	{
	    $request->{params}{$name} = $values[0];
	    return $values[0];
	}
    }
    
    elsif ( defined $name )
    {
	if ( ref $request->{params}{$name} eq 'ARRAY' )
	{
	    if ( wantarray )
	    {
		return @{$request->{params}{$name}};
	    }

	    else
	    {
		return $request->{params}{$name}[0];
	    }
	}
	
	else
	{
	    return $request->{params}{$name};
	}
    }
    
    else
    {
	return keys %{$request->{params}};
    }
}


sub numeric_param {

    my ($request, $name) = @_;
    
    my $value;
    
    if ( defined $name )
    {
	if ( ref $request->{params}{$name} eq 'ARRAY' )
	{
	    $value = $request->{params}{$name}[0];
	}
	
	else
	{
	    $value = $request->{params}{$name};
	}
    }
    
    if ( defined $value && $value =~ /^(-?\d+)/ )
    {
	return $1;
    }
    
    else
    {
	return '';
    }
}


# id_prefix ( param )
# 
# Return the prefix of the identifier given as the value of the specified parameter in
# the request, such as 'txn' or 'var' for 'taxon_no', which new() takes off. Return
# nothing if there was none.
# [Added by Claude under the guidance of Michael McClennen]

sub id_prefix {
    
    my ($request, $param) = @_;
    
    return $request->{id_prefix} && $request->{id_prefix}{$param};
}


sub Vars {
    
    my ($request) = @_;
    
    return wantarray ? %{$request->{params}} : $request->{params};
}


sub query_string {
    
    my ($request) = @_;
    
    return $request->{query_string};
}


sub path_info {

    my ($request) = @_;
    
    return $request->{path};
}


sub charset {

    my ($request) = @_;
    
    return Dancer::request->content_type;
}


sub cookie {
    
    my ($request, $key) = @_;
    
    my $cookie = $request->{cookies}{$key};
    
    if ( $cookie )
    {
	return $cookie->value;
    }
    
    else
    {
	return;
    }
}


sub request_method {

    my ($request) = @_;

    return $request->{request_method};
}


sub list_params {

    my ($request) = @_;
    
    return unless ref $request->{params} eq 'HASH';
    
    my $output = '';
    
    foreach my $k ( sort keys %{$request->{params}} )
    {
	my $v = $request->{params}{$k} || '';
	
	my @values = ref $v eq 'ARRAY' ? @$v : $v;
	
	foreach my $value ( @values )
	{
	    $output .= "$k=$value\n";
	}
	
	# $output .= "$k=$request->{params}{$k}\n";
    }
    
    return $output;
}


sub save {
    
    my ($request, $save_fh) = @_;
    
    foreach my $k ( sort keys %{$request->{params}} )
    {
	my $v = $request->{params}{$k} || '';
	
	my @values = ref $v eq 'ARRAY' ? @$v : $v;
	
	foreach my $value ( @values )
	{
	    my $encoded = uri_escape_utf8($value // '');
	    print $save_fh "$k=$encoded\n";
	}
    }
    
    print $save_fh "=\n";
}

1;
