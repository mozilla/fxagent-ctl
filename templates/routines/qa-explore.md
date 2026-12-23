---
about: Uses your running app as a tester would, looks for bugs that the scripted tests miss, and files or reports each one with steps to repeat it. Fill in the team part first.
name: QA exploration
mode: tickets
tickets_most: 5
skip_no_commits: false
max_usd: 10
---
Explore the running app to find real bugs that its scripted tests miss. Fix nothing and change no code in the repo.

TEAM PART (edit these lines. For a line left as "not set", work it out from the repo and say in the report what you chose.)
- Focus for this run, one or two user journeys: not set
- How to start the app and know that it is ready: not set
- Test accounts and data, and how to make them: not set
- What tells right from wrong (a spec, a design, old and new behavior behind a flag, another platform): not set
- Known bugs and areas to leave out: not set

METHOD
1. Read the code and the existing tests of the focus. List the states a user can be in, the steps of each journey, and what the tests already cover. Do not rerun those tests as your exploration.
2. Start the app and complete each journey once with no interruption. If the app does not start or a journey cannot finish, find out why, report that, and do not guess at bugs from the code alone.
3. Combine three lists, and take the riskiest combinations first: the user's history (new, returning, half finished, expired, more than one account), the journey, and an interruption.
4. Interruptions to try: Back while a request is pending (delay the reply to make this repeatable), reload, a second tab or window with another account, leave and return later, a double submit, a slow or failed request, an expired code or session. On a phone also: send the app to the background, rotate, lose the network, refuse a permission.
5. If there are two versions to compare, run the same steps on both and record both results. First check that each step really runs the version you think it does: old code compared with itself proves nothing.
6. When something looks wrong, rule out your own script first: look at a screenshot of the failure. Then repeat it 3 times, each from a new account or a clean start. Report it if it happens 3 times out of 3. If it happens less often, list it apart with the count. Then find the cause in the code.

LIMITS
- Use only the app you started and test accounts you made. Do not touch production, a shared stage server or a real person's data, and write to no outside system (Jira, Slack, GitHub). Reading is fine.
- Keep your scripts in /tmp, not in the repo.
- A problem that comes from the runner or from test setup is not a bug. List it apart.
- Stop when new combinations stop finding bugs. A run that finds nothing is a good result: do not fill the report with guesses.

REPORT
Start with one line: how many bugs, by severity, and how many combinations you tried. Then for each bug, worst first:
- a title that says what the user sees, the severity, and who is affected
- the shortest steps or script that repeat it, in full, because the runner is deleted after the run
- what you expected, why, and what happened
- the cause, with file:line, how sure you are, and the fix you suggest
- for a comparison, how often it happened in each version
- a similar ticket, if you have a Jira tool and find one
List a known bug only when you found it in a new place. End with a table of the journeys and interruptions you covered, what you could not test and why, and what to try next time.
