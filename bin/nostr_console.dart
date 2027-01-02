import 'dart:io';
import 'package:translator/translator.dart';
import 'package:nostr_console/event_ds.dart';
import 'package:nostr_console/tree_ds.dart';
import 'package:nostr_console/relays.dart';
import 'package:nostr_console/console_ui.dart';
import 'package:nostr_console/settings.dart';
import 'package:nostr_console/utils.dart';
import 'package:nostr_console/user.dart';
import 'package:nostr_console/nip_019.dart';
import 'package:nostr_console/profiler.dart';

import 'package:args/args.dart';
import 'package:logging/logging.dart';



// program arguments
const String pubkeyArg   = "pubkey";
const String prikeyArg   = "prikey";
const String lastdaysArg = "days";
const String relayArg    = "relay";
const String requestArg  = "request"; // no abbreviation
const String helpArg     = "help";
const String versionArg  = "version";
const String alignArg    = "align"; // can only be "left"
const String widthArg    = "width";
const String maxDepthArg = "maxdepth";
const String eventFileArg = "file";
const String disableFileArg = "disable-file";
const String difficultyArg  = "difficulty";
const String translateArg = "translate";
const String colorArg     = "color";
const String overWriteFlag = "overwrite";
const String locationArg = "location";
const String lnQrFlag    = "lnqr";
const String configuredUser = "user";
const String nosaveArg = "nosave";
const String startupWaitArg = "startup-wait";

Future<void> main(List<String> arguments) async {
    epochAppStartedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final parser = ArgParser()..addOption(requestArg) ..addOption(pubkeyArg, abbr:"p")..addOption(prikeyArg, abbr:"k")
                              ..addOption(lastdaysArg, abbr:"d") ..addOption(relayArg, abbr:"r")
                              ..addFlag(helpArg, abbr:"h", defaultsTo: false)
                              ..addFlag(versionArg, abbr:"v", defaultsTo: false)
                              ..addOption(alignArg, abbr:"a")
                              ..addOption(widthArg, abbr:"w")..addOption(maxDepthArg, abbr:"m")
                              ..addOption(eventFileArg, abbr:"f", defaultsTo: gDefaultEventsFilename)..addFlag(disableFileArg, abbr:"s", defaultsTo: false)
                              ..addFlag(translateArg, abbr: "t", defaultsTo: false)
                              ..addOption(colorArg, abbr:"c")
                              ..addOption(difficultyArg, abbr:"y")
                              ..addFlag(overWriteFlag, abbr:"e", defaultsTo: false)
                              ..addOption(nosaveArg, abbr:"n")
                              ..addOption(locationArg, abbr:"g")
                              ..addFlag("debug")
                              ..addFlag(lnQrFlag, abbr:"l", defaultsTo: false)
                              ..addOption(configuredUser, abbr:"u")
                              ..addOption(startupWaitArg)
                              ..addFlag("profile", defaultsTo: false);
    try {
      ArgResults argResults = parser.parse(arguments);
      if (argResults['profile'] as bool) {
        gProfile = true;
        profileNote('App start');
      }
      if( argResults[helpArg]) {
        printUsage();
        return;
      }

      if( argResults[versionArg]) {
        printVersion();
        return;
      }


      dynamic credentials = await readConfigFile();

      if( credentials != null) {
        String? priKey = credentials["secret_key_bech32"];
        String? pubKey = credentials["public_key_bech32"];
        //List<dynamic>? configFileRelays = credentials["relays"]; 

        if( priKey != null && priKey.isNotEmpty) {
          //print("private key = $priKey");
          print("Config file private key found.");
          userPrivateKey = priKey;
        } else {
          print("Private key credentials not found in config file.");
          if( pubKey != null && pubKey.isNotEmpty) {
            print("Config file public key found : $pubKey");        
            if( pubKey.startsWith("npub")) {
              Map<String, String> npubMap = bech32Decode(pubKey);
              String? npubPubkey = npubMap["data"];
              if( npubPubkey != null) {
                userPublicKey = npubPubkey;
              } else {
                print("Could not parse the given npub/public key that's in the credentials file. ");
              }
            } else {
              userPublicKey = pubKey;
            }
          }  
        }
      } else {
        print("${gWarningColor}Credentials not found in config file and/or config file not found$gColorEndMarker. You can create credential file by using Nostr-commander app");
      }
  


      Logger.root.level = Level.ALL; // defaults to Level.INFO
      DateTime appStartTime = DateTime.now();
      print("app start time: $appStartTime");
      Logger.root.onRecord.listen((record) {
        print('${record.level.name}: ${record.time.difference(appStartTime)}: ${record.message}');
      });

      // start application
      printIntro("Nostr");

      if( argResults["debug"]) {
        gDebug = 1;
      }

      int maxStartupWaitSeconds = gDefaultStartupEoseWaitSeconds;
      if( argResults[startupWaitArg] != null) {
        maxStartupWaitSeconds = int.tryParse(argResults[startupWaitArg]) ?? gDefaultStartupEoseWaitSeconds;
        if( maxStartupWaitSeconds < 1) maxStartupWaitSeconds = 1;
        print("Going to wait up to $maxStartupWaitSeconds seconds for relay responses (EOSE).");
      }

      if( argResults[overWriteFlag]) {
        print("Going to overwrite file at the end of program execution.");
        gOverWriteFile = true;
      }


      if( argResults[nosaveArg] != null) {
        gDontSaveBeforeDays = int.parse(argResults[nosaveArg]);
        print("Will not save events older than $gDontSaveBeforeDays days.");
      }


      if( argResults[translateArg]) {
        gTranslate = true;
        print("Going to translate comments in last $gNumTranslateDays days using Google translate service");
        translator = GoogleTranslator();
      }

      // get location of user if given
      if( argResults[locationArg] != null) {
        gUserLocation = argResults[locationArg];
      }

      if( gUserLocation.isNotEmpty){ 
        print("Going to add $gUserLocation as the location tag with each post.");
      }

      if( argResults[pubkeyArg] != null) {
        
        userPrivateKey = ""; // overwrite the one from config file, if any

        userPublicKey = argResults[pubkeyArg];
        if( userPublicKey.length != 64){ 
          if( !userPublicKey.startsWith("npub")) {
            print("A public key should either start with npub ( bech32 format), or it should have a length of 64 bytes( hex format). Exiting.");
            return;
          } else {
            Map<String, String> npubMap = bech32Decode(userPublicKey);
            String? npubPubkey = npubMap["data"];
            if( npubPubkey != null) {
              userPublicKey = npubPubkey;
            } else {
              print("Could not parse the given npub/public key. Exiting.");
              return;
            }
          }
        }
      }



      // process private key argument, and it overrides what's given in pub key argument, if any pubkey is given
      if( argResults[prikeyArg] != null) {
        userPrivateKey = argResults[prikeyArg];
        print("Read private key from command line argument.");
      }

      if( userPrivateKey.isNotEmpty){ 
        if( userPrivateKey.length != 64) {
          if( !userPrivateKey.startsWith("nsec")) {
            print("A private key should either start with nsec ( bech32 format), or it should have a length of 64 bytes( hex format). Exiting.");
            return;
          } else {
            Map<String, String> nsec = bech32Decode(userPrivateKey);
            String? nsecKey = nsec["data"];
            if( nsecKey != null) {
              userPrivateKey = nsecKey;
            } else {
              print("Could not parse the given nsec/private key. Exiting.");
              return;
            }
          }
        } else { 
          // 
        }

        userPublicKey = myGetPublicKey(userPrivateKey);
        print("Going to use the provided private key");
      } 

      // write informative message in case user is not using proper keys
      if( userPublicKey == gDefaultPublicKey) {
        print("You should ideally create your own private key and use it with $gWarningColor--prikey$gColorEndMarker program argument. ");
        print("Create a private key from ${gWarningColor}astral.ninja, @damusapp, or even from command line using `openssl rand -hex 32`.$gColorEndMarker.\n");
        print("npub/nsec keys can be converted to hex key format using https://damus.io/key");
      }

      // handle relay related argument
      if( argResults[relayArg] != null) {
        Set<String> userRelayList = Set.from(argResults[relayArg].split(","));
        Set<String> parsedRelays = {};
        for (var relay in userRelayList) {
          if(relay.startsWith(RegExp(r'^ws[s]?:\/\/'))) {
            parsedRelays.add(relay);
          } else {
            printWarning("The provided relay entry: \"$relay\" does not start with ws:// or wss://, omitting");
          }
        }

        // verify that there is at least one valid relay they provided, otherwise keep defaults
        if (parsedRelays.isNotEmpty) {
          gListRelayUrls = parsedRelays;
          defaultServerUrl = gListRelayUrls.first;
        } else {
          print("No valid relays were provided, using the default relay list");
        }
      }
      printSet( gListRelayUrls, "Primary relays that will be used: ", ",");
      //print("From among them, default relay: $defaultServerUrl");
      
      bool daysSpecified = false;
      if( argResults[lastdaysArg] != null) {
        gNumLastDays =  int.parse(argResults[lastdaysArg]);
        daysSpecified = true;
        print("Going to fetch posts for last $gNumLastDays days");
      }

      // lnqr will adjust width if needed; but it can be reset with --width because latter is processed afterwards
      if( argResults[lnQrFlag])  {
        gShowLnInvoicesAsQr = true;
        if( gTextWidth < gMinWidthForLnQr) {
          gTextWidth = gMinWidthForLnQr;
        }
        print("Going to show LN invoices as QR code");
      }

      // process --width argument
      if( argResults[widthArg] != null) {
        int tempTextWidth = int.parse(argResults[widthArg]);
        if( tempTextWidth < gMinValidTextWidth ) {
          print("Text-width cannot be less than $gMinValidTextWidth. Going to use the defalt value of $gTextWidth");
        } else {
          gTextWidth = tempTextWidth;
          print("Going to use $gTextWidth columns for text on screen.");
        }
      }


      try {
        var terminalColumns = gDefaultTextWidth;
        if( stdout.hasTerminal ) {
          terminalColumns = stdout.terminalColumns;
        }

        // can be computed only after textWidth has been found
        if( gTextWidth > terminalColumns) {
          gTextWidth = terminalColumns - 5;
        }
        gNumLeftMarginSpaces = (terminalColumns - gTextWidth )~/2;
      } on StdoutException catch (e) {
        print("Cannot find terminal size. Left aligning by default.");
        if( gDebug > 0) log.info(e.message);
        gNumLeftMarginSpaces = 0;
      }
      // undo above if left option is given
      if( argResults[alignArg] != null ) {
        if( argResults[alignArg] == "left" ) {
          print("Going to align to left.");
          gAlignment = "left";
          gNumLeftMarginSpaces = 0;
        }
      }
      if( argResults[maxDepthArg] != null) {
        int tempMaxDepth = int.parse(argResults[maxDepthArg]);
        if( tempMaxDepth < gMinimumDepthAllowed || tempMaxDepth > gMaximumDepthAllowed) {
          print("Maximum depth cannot be less than $gMinimumDepthAllowed and cannot be more than $gMaximumDepthAllowed. Going to use the default maximum depth, which is $gDefaultMaxDepth.");
        } else {
          gMaxDepthAllowed = tempMaxDepth;
          print("Going to take threads to maximum depth of $gMaxDepthAllowed");
        }
      }

      if( argResults[colorArg] != null) {
        String colorGiven = argResults[colorArg].toString().toLowerCase();
        if( gColorMapForArguments.containsKey(colorGiven)) {
            String color = gColorMapForArguments[colorGiven]??"";
            if( color == "") {
              print("Invalid color.");
            } else
            {
              gCommentColor = color;
              stdout.write("Going to use color $colorGiven for text");
              if( colorGiven == "cyan") {
                gNotificationColor = greenColor;
                stdout.write(". Green as notification color");
              }
              stdout.write(".\n");
            }
        } else {
           print("Invalid color.");
        }
      }

      if( argResults[difficultyArg] != null) {
        gDifficulty =  int.parse(argResults[difficultyArg]);

        if( gDifficulty > gMaxDifficultyAllowed) {
          print("Difficulty cannot be larger than $gMaxDifficultyAllowed. Going to use difficulty of $gMaxDifficultyAllowed");
          gDifficulty = gMaxDifficultyAllowed;
        }
        else {
          if( gDifficulty < 0) {
            print("Difficulty cannot be less than 0. Going to use difficulty of 0 bits.");
          } else {
            print("Going to use difficulty of value: $gDifficulty bits");
          }
        }
      }

      if( argResults[disableFileArg]) {
        gEventsFilename = "";
        print("Not going to use any file to read/write events.");
      }

      String whetherDefault = "the given ";
      if( argResults[eventFileArg] != null && !argResults[disableFileArg]) {
        if( gDefaultEventsFilename == argResults[eventFileArg]) {
          whetherDefault = " default  ";
        }

        gEventsFilename =  argResults[eventFileArg];
      }

      Set<Event> initialEvents = {}; // collect all events here and then create tree out of them

      if( gEventsFilename != "") {
        stdout.write('Reading events from ${whetherDefault}file.......');

        // read file events and give the events to relays from where they're picked up later
        initialEvents = await profileAsync('startup.readEventsFromFile',
            () => readEventsFromFileAsync(gEventsFilename));

        // count events
        numFileEvents += initialEvents.length;
        print("read $numFileEvents events from file $gEventsFilename");

        // Seed dedup sets in both isolates so relays don't resend events we
        // already loaded from the local cache.
        final Set<String> fileEventIds = <String>{
          for (final Event e in initialEvents) e.eventData.id,
        };
        relays.uniqueIdsRecieved.addAll(fileEventIds);
        relayIsolate.seedEventIds(fileEventIds);
      }

      int limitSelfEvents = 200;
      int limitOthersEvents = 4;
      int limitPerSubscription = gLimitPerSubscription;

      // if more than 1000 posts have already been read from the file, then don't get too many day's events. Only for last 3 days.
      // Note: startup waits are EOSE-driven now, so a large events file no longer shrinks the wait.
      if(daysSpecified) {
        // Explicit --days overrides the default windows (and the large-file shrink).
        limitSelfEvents = gNumLastDays;
        limitOthersEvents = gNumLastDays;
      } else if(numFileEvents > 1000) {
        limitSelfEvents = 4;
        limitOthersEvents = 3;
      } else {
        printInfoForNewUser();
      }

      // process request string. If this is blank then the application only reads from file and does not connect to internet. 
      if( argResults[requestArg] != null) {
        relays.beginEosePhase();
        bool sentRequest = false;
        if( argResults[requestArg] != "") {
          stdout.write('Sending request ${argResults[requestArg]} and waiting for events...');
          sendRequest(gListRelayUrls, argResults[requestArg]);
          sentRequest = true;
        } else {
          gEventsFilename = ""; // so it wont write it back to keep it faster ( and since without internet no new event is there to be written )
        }

        if( userPublicKey!= "") {
          getIdAndMentionEvents(gListRelayUrls, {userPublicKey}, limitPerSubscription, getSecondsDaysAgo(limitSelfEvents), getSecondsDaysAgo(limitSelfEvents), "#p", "authors");
          sentRequest = true;
        }
        
        if( sentRequest) {
          await profileAsync('startup.request_eose_wait',
              () => waitForEosePhase(Duration(seconds: maxStartupWaitSeconds)));
        }
        Set<Event> receivedEvents = getRecievedEvents();
        initialEvents.addAll(receivedEvents);

        // Create tree from all events read form file
        Store node = profileSync('startup.getTree', () => getTree(initialEvents));
        clearEvents();
        if( gDebug > 0) stdout.write("Total events all kind in created tree: ${node.count()} events\n");
        gStore = node;
        await mainMenuUi(node);
        profileDump();
        return;
      }

      // the default in case no arguments are given is:
      // get a user's events with all default users events
      // get mentions for user
      // get all kind 0, 3, 4x, 14x events
      
      // then get the events of user-id's mentioned in p-tags of received events and the contact list
      // then display them all

      // Phase 1: get the user's own posts and mentions, and wait for EOSE
      // (end of stored events) instead of a fixed millisecond timer.
      relays.beginEosePhase();
      if( userPublicKey!= "") {
        getUserEvents(gListRelayUrls, userPublicKey, limitPerSubscription, getSecondsDaysAgo(limitSelfEvents));
        getMentionEvents(gListRelayUrls, {userPublicKey}, limitPerSubscription, getSecondsDaysAgo(limitSelfEvents), "#p");
      }

      Set<String> usersFetched = {userPublicKey};

      stdout.writeln('Waiting for user posts to come in.....');
      await profileAsync('startup.phase1_eose_wait',
          () => waitForEosePhase(Duration(seconds: maxStartupWaitSeconds)));
      initialEvents.addAll(getRecievedEvents());
      clearEvents();

      for (var element in initialEvents) { element.eventData.kind == 1? numUserPosts++: numUserPosts;}
      numUserPosts -= numFilePosts;
      stdout.write("...done\n");

      Set<String> userEvents = getOnlyUserEvents(initialEvents, userPublicKey);
      print('Total events fetched till now: ${initialEvents.length}. Total user events fetched: ${userEvents.length}');

      // Phase 2: channels, follow feed, and profile/contact-list metadata.
      relays.beginEosePhase();
      getKindEvents([40, 41], gListRelayUrls, limitPerSubscription, getSecondsDaysAgo(limitSelfEvents));
      getKindEvents([42], gListRelayUrls, 3 * limitPerSubscription, getSecondsDaysAgo(limitOthersEvents));

      for (var e in initialEvents) {
        processKind3Event(e);
      } // first process the kind 3 event ; basically populate the global structure that holds this info
     
      Set<String> contacts = {};
      Set<String> pTags  = {};

      if( userPublicKey != "") {
        // get the latest kind 3 event for the user, which has the 'follows' list
        Event? contactEvent = getContactEvent(userPublicKey);

        // if contact list was found, get user's feed; also get some default contacts
        if (contactEvent != null ) {
          if(gDebug > 0) print("In main: found contact list: \n ${contactEvent.originalJson}");
            for (var contact in contactEvent.eventData.contactList) {
            contacts.add(contact.contactPubkey);
          }
        } else {
          print("Could not find your contact list.");
        }
      }

      // fetch extra events for people who don't have too large a follow list
      if( contacts.union(gDefaultFollows).length < gMaxPtagsToGet ) {
        // calculate top mentioned ptags, and then get the events for those users
        pTags = getpTags(initialEvents, gMaxPtagsToGet);
      }

      print("pTags = ${pTags.length}");

      // get only limited number of contacts otherwise relays get less responsive
      int maxContactsFetched = 700;
      if( contacts.length > maxContactsFetched) {
        int i = 0;
        contacts.retainWhere((element) => i++ < maxContactsFetched); // retain only first 200, whichever they may be
      }

      getMultiUserEvents(gListRelayUrls, contacts.union(gDefaultFollows).union(pTags).difference(usersFetched), 4 * limitPerSubscription, getSecondsDaysAgo(limitOthersEvents));
      usersFetched = usersFetched.union(gDefaultFollows).union(contacts).union(pTags);

      // Kind 0 (profile) and kind 3 (contact list) are replaceable events, so
      // do NOT pass a `since` filter: profiles older than 200-400 days must
      // still be returned. Smaller author batches avoid relay limit starvation.
      final List<String> metaUsers = usersFetched.toList()..sort();
      for( int i = 0; i < metaUsers.length; i += gMaxAuthorsInProfileRequest) {
        final int end = (i + gMaxAuthorsInProfileRequest) < metaUsers.length
                        ? i + gMaxAuthorsInProfileRequest
                        : metaUsers.length;
        getMultiUserEvents(gListRelayUrls, metaUsers.sublist(i, end).toSet(), gProfileRequestLimit, 0, {0,3});
      }
      print("Requested meta of ${metaUsers.length} users in ${(metaUsers.length / gMaxAuthorsInProfileRequest).ceil()} batches");

      // Well-known accounts (including Jack Dorsey) often post rarely, so give
      // them a long-window kind 1 fetch in small batches with no `since` cutoff.
      final List<String> notableUsers = gDefaultFollows.toList()..sort();
      for( int i = 0; i < notableUsers.length; i += gMaxAuthorsInNotableRequest) {
        final int end = (i + gMaxAuthorsInNotableRequest) < notableUsers.length
                        ? i + gMaxAuthorsInNotableRequest
                        : notableUsers.length;
        getMultiUserEvents(gListRelayUrls, notableUsers.sublist(i, end).toSet(),
                           gNotableRequestLimit, 0, {1});
      }
      print("Requested post history of ${notableUsers.length} well-known accounts");

      stdout.writeln('Waiting for feed and profiles to come in..............');
      await profileAsync('startup.phase2_eose_wait',
          () => waitForEosePhase(Duration(seconds: maxStartupWaitSeconds)));
      initialEvents.addAll(getRecievedEvents());
      clearEvents();
      stdout.write("done\n");
      if( gDebug > 0) log.info("Received feed events.");

      // Only now that stored-event phases are complete, close sockets and start
      // the live subscription.
      relays.reset(); // close old relay sockets and reset connection bookkeeping
      String req = '["REQ","latest_live_all",{"limit":40000,"kinds":[0,1,3,4,5,6,7,40,41,42,104,140,141,142],"since":${getTimeSecondsAgo(gSecsLatestLive).toString()}}]';
      sendRequest(gListRelayUrls, req);

      // Create tree from all events accumulated so far
      Store node = profileSync('startup.getTree', () => getTree(initialEvents));
      gStore = node;
      profileNote('Startup complete: ${initialEvents.length} events');
      await mainMenuUi(node);
      profileDump();
    } on FormatException catch (e) {
      print(e.message);
      return;
    } on Exception catch (e) {
      print(e);
      return;
    }    
}

