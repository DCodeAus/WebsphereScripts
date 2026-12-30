# =============================================================================
# check_apps.py
# =============================================================================
#
# WHAT THIS FILE DOES (in plain terms)
# -----------------------------------------------------------------------------
# This is NOT a normal Python script you run with the "python" command. It's
# written in Jython (Python that runs inside Java), and it's meant to be run
# BY WebSphere's own "wsadmin" tool, which already understands WebSphere
# objects like "AdminApp" and "AdminControl" below - you won't find those
# defined anywhere in this file; wsadmin provides them automatically.
#
# washealthcheck.sh calls this file for you, like this:
#   wsadmin.sh -lang jython -f check_apps.py <serverName> [app1 app2 ...]
#
# For each application name given (or every deployed application, if none
# are given), it asks WebSphere "is this application actually running right
# now?" and prints one line of output per application, in this format:
#
#   APPSTATUS:<application name>:<state>
#
# where <state> is one of:
#   STARTED           - the application is running normally
#   STOPPED           - the application exists but is not running
#   ERROR(<details>)  - something went wrong while checking (see <details>)
#
# washealthcheck.sh reads these lines back and treats anything that isn't
# STARTED as a failure.
#
# What you need first: nothing extra. washealthcheck.sh passes it to wsadmin
# with the connection and credential settings from your .conf file.
# What it asks: nothing; it never prompts.
# What to do next: nothing. If an app shows ERROR(...), check SERVER_NAME and
# the exact application name (see Troubleshooting in README.md).
# =============================================================================

import sys


def getAppState(appName, serverName):
    """
    Ask WebSphere whether one specific application is running.

    This works by finding the "ApplicationManager" - a built-in WebSphere
    component (an "MBean", short for Managed Bean) that exists once per
    server and knows the running/stopped state of every application
    deployed to that server - and then asking it directly.
    """
    try:
        # queryNames() searches WebSphere for something matching this
        # pattern. "process=%s" narrows the search to our specific server,
        # since there could be an ApplicationManager for other servers too.
        appMgrNames = AdminControl.queryNames(
            'type=ApplicationManager,process=%s,*' % serverName)

        if not appMgrNames:
            # Nothing matched - most likely the server name is wrong, or
            # the server this script is talking to isn't actually running.
            return 'ERROR(no ApplicationManager MBean found for server %s)' % serverName

        # queryNames() can return more than one match separated by newlines
        # in unusual setups; we only need the first one.
        appMgr = appMgrNames.splitlines()[0]

        # Call the "isApplicationRunning" method on that ApplicationManager,
        # passing in the application name we care about. This is the same
        # question WebSphere itself would answer if you looked at the
        # admin console.
        running = AdminControl.invoke(appMgr, 'isApplicationRunning', appName)

        if running == 'true':
            return 'STARTED'
        else:
            return 'STOPPED'

    except:
        # Something unexpected happened (wrong app name, connection
        # problem, etc.) - report it instead of crashing the whole script,
        # so one bad app name doesn't stop us from checking the rest.
        return 'ERROR(%s)' % str(sys.exc_info()[1])


# --- Main part of the script -------------------------------------------------
# sys.argv holds the arguments wsadmin passed us after "-f check_apps.py":
#   sys.argv[0] = the server name (always required)
#   sys.argv[1:] = zero or more application names to check

args = list(sys.argv)

if len(args) < 1 or not args[0]:
    print 'APPSTATUS_FATAL:missing server name argument'
    sys.exit(1)

serverName = args[0]

# Keep only non-empty application names.
apps = [a for a in args[1:] if a.strip()]

# If no application names were given, ask WebSphere for the full list of
# deployed applications and check every one of them.
if len(apps) == 0:
    listed = AdminApp.list()
    apps = [a.strip() for a in listed.splitlines() if a.strip()]

if len(apps) == 0:
    print 'APPSTATUS_FATAL:no applications found to check'
    sys.exit(1)

# Check each application in turn and print the result in the format
# washealthcheck.sh expects to read back.
for app in apps:
    state = getAppState(app, serverName)
    print 'APPSTATUS:%s:%s' % (app, state)
