# Operating Metronome Web

Use this guide for day-to-day scheduling, alerting and troubleshooting. For installation, backups and coordinator recovery, see the [deployment runbook](DEPLOYMENT.md). The [changelog](../CHANGELOG.md) covers the unreleased history. The commit references below point to the changes behind each procedure.

## Schedule a job

Sign in with an admin account and choose **New Job**. A viewer can inspect runs and logs. An operator can also trigger jobs and control their lifecycle. See [account setup and roles](../README.md#authentication-and-security) for access details.

| When the command should run | Schedule | Example |
| --- | --- | --- |
| At a fixed interval | Interval | Every five minutes |
| At a specific weekday and time | Cron | `0 9 * * 1-5` for weekdays at 09:00 |
| On a calendar rule | Timer | `daily` for a daily calendar event |
| Once at a future time | One-shot | Pick the date, time and timezone in the editor |

Set the command and working directory for the service account. Put credentials in **Secrets** and bind them by name under **Secret references**. Ordinary environment values are stored as text. For multi-site installations, choose placement when creating the job. Existing local jobs stay local.

Before saving, choose how to handle an execution that outlasts its interval. The default skips overlapping starts. Queueing waits for the current retry chain to finish. Cancelling the previous execution interrupts its work. Check the [execution limits](../README.md#execution-policies-and-limits) before enabling retries for commands with side effects.

After saving, check the forecast on the job detail page. **Trigger Now** executes the real command. **Pause** lets an active command finish, while **Stop** cancels active and queued work. Saving a stopped job in the editor restarts it.

Related commits include `fa597be` (roles and controls), `cff9af6` (account login), `a63eed0` (execution policies) and `a3e984a` (runner placement).

## Find and organize jobs

Open **Jobs Inventory**. Search by name, ID or description, then narrow the results by status, scheduler type, exact tag, group or notification channel. Select **Ungrouped** to find jobs that still need a label.

The badges under each job name show enabled notification channels with at least one lifecycle event selected. Filter by a specific channel, **Any active channel** or **No active channels**. Open **Job Configuration** to see events, failure thresholds and inactive attachments. Quiet hours and maintenance can temporarily suppress delivery without changing the badges.

1. As an admin, check one or more jobs. **Select page** selects eligible jobs on the current page.
2. Choose **New group**, enter a label, select a color and click **Apply group**. For example, put HTTP checks in a blue **Websites** group and DNS checks in an amber **DNS** group.
3. To move jobs, select an existing group and apply it. Changing the color affects every badge with that label. **Remove from group** clears membership for the selected jobs.
4. Sort by **Group** to bring matching badges together. Click the same heading again to reverse the order. The other sortable fields are name, type, schedule, next fire time and last run status. On phones, use the sort menu above the cards.

Sorting applies to all matches before pagination. The page refreshes next fire times and statuses every 10 seconds while keeping the rows in place. Reload to reorder by the latest values.

| Task | Scope |
| --- | --- |
| Assign a group | One optional group per job, local to this instance. Groups stay in SQLite and are excluded from job exports and cluster synchronization. |
| Pause, resume or trigger a tag | Operators and admins affect **every job with the exact tag**, including jobs outside the current group, page or other filters. A job can have several tags. |
| Delete selected jobs | Admins confirm the selected list. Deletion cancels active work and removes history and logs. Workflow references can block individual deletions. Review the deleted and skipped counts. |

A name-only edit preserves the ID, schedule, active work and workflow links. Use the ID from job details for API requests and maintenance scopes. Older jobs retain their original IDs. New browser jobs and API creations without an explicit ID receive UUIDv4 identifiers.

Related commits include `7cc2b37` (identity), `c7b5f6a` (selection and deletion), `08e3838` (live fields) and `4e07733` (groups and sorting).

## Plan a recurring outage

First check the active timezone in **Config**. A change to the server timezone takes effect after restart. An empty setting displays UTC while local schedules and quiet hours follow the host clock. An explicit timezone on a timer or one-shot takes precedence for that schedule. Shared schedules use the coordinator clock.

| Situation | Control | Result |
| --- | --- | --- |
| A router restarts every morning at 04:00 | In the local job editor, add quiet hours for all seven days from 03:58 to 04:05 and choose **Pause scheduled executions** | Scheduled starts and retries are skipped during the window. Existing commands finish. Missed starts are never replayed. |
| A nightly backup makes a service slow, but measurements are useful | Choose **Suppress notifications only** | Checks continue and results remain in history and statistics. |
| A one-time migration affects several services | Open **Maintenance** and set a UTC start and end for the global scope or an exact job or workflow ID | Choose independently whether to suppress scheduled starts and notification deliveries. |

Both quiet modes silence job alerts and freeze the failure counters. Manual starts remain available. A pause wins when windows overlap. A Sunday window from 23:55 to 00:15 continues through Monday 00:14. The end time is exclusive.

Quiet hours apply to local jobs, including linked jobs in scheduled workflows. Workflow alerts have separate settings. Shared jobs do not support quiet hours. For the JSON representation and how to clear windows, see [Quiet hours](../README.md#quiet-hours).

Related commits include `6a8bec8` (maintenance), `9d038b0` (timezone) and `2402d4d` (quiet hours).

## Set up and verify alerts

1. As an admin, open **Notifications → Manage channels** and create an enabled email, webhook or local command channel. For email, enter up to 16 recipients. Configure the relay on the channel or leave the relay fields at their defaults to use the [service SMTP settings](../README.md#channel-types).
2. For an authenticated channel relay, save the password in **Secrets** and select it alongside the SMTP username. STARTTLS defaults to port 587 and implicit TLS to 465. The service host needs `curl` with SMTP and TLS support.
3. Save and test the channel. Refresh **Recent deliveries** to see the result and diagnostic detail. For email, a successful result means the relay accepted the message. Check the recipient mailbox as well.
4. Attach the channel in the job or workflow editor. Pick the events and consecutive failure threshold. Enable recovery if you want a follow-up when execution succeeds.

For a threshold of two, a failed execution with three attempts counts as one failure. A second failed execution can raise the alert. Once delivered, further failures in that incident do not repeat it. A skipped execution neither advances the failure count nor clears it.

If a failure alert fails to reach the channel, the next qualifying failure can trigger another delivery. There is no immediate resend of the original message. If no delivery appears, check the attachment, selected events, threshold, quiet hours and maintenance scope. A channel test alone does not exercise those rules.

Related commits include `ee15961` (multiline commands), `d1414f4` and `ddf3bd3` (email and summaries), and `dc88bc9` (delivery failures).

## Investigate a missed or failed run

1. Check the job state and next fire time. For a shared job, check placement, catalog freshness and grant status before triggering anything. Follow the [coordinator runbook](DEPLOYMENT.md#verifying-shutdown-and-clearing-an-uncertain-grant) if the execution outcome is uncertain.
2. Check **Scheduler Runtime** for occupied slots and a full queue. Jobs waiting through delays or retries can occupy slots. A full queue rejects manual triggers with HTTP 409 and skips scheduled work. Check overlap policy if the previous execution is still running.
3. Open **Run History** on the job detail page. It checks for changes every five seconds. Expand an attempt to compare stdout, stderr, exit code and duration. Retry attempts have separate rows. Check **Execution trends** for a longer pattern.
4. In **Job Runtime Logs**, switch between **Newest first** and **Oldest first**. Polling preserves that order. For an incident report, use **Logs**, filter by job, severity, literal text and UTC start time, then download text or JSONL. Export before retention removes the rows.
5. For a workflow, inspect the node that failed and the branch conditions. Replay uses the **current graph** and reruns the selected node and its descendants. Check for repeat side effects first. Replay requires a retained completed run with matching node IDs and settled results for the nodes that will be reused.

Related commits include `a63eed0` (execution policies), `62ffcce` (history), `4ae937b` and `c525e02` (workflows), `47bc21d` and `7490a6c` (log order), and `1829838` (history refresh).

## Move definitions or restore an instance

Use **Import / Export** to move definitions. Choose JSON to carry job metadata such as tags and quiet hours. Check the target for referenced secret names and notification channels. Run a dry run before importing, then verify workflow channel attachments and recreate local group assignments as needed. Shared jobs are managed through the primary and coordinator.

For a full restore, follow the [backup and upgrade procedure](DEPLOYMENT.md#install-the-web-app-and-update-releases). A definition export omits run history, encrypted secret values, tokens and local group assignments. Keep the original encryption key with the protected recovery materials. Replacing it leaves existing secrets unreadable.

Admins can review successful changes in **Audit**. For automation, see the [API and token reference](../README.md#rest-api-importexport-and-audit).

Related commits include `e774de2` (SQLite migrations), `4fd8de2` (secrets), `5edc6e8` (API, transfer and audit), `484ffc2` (key setup) and `cbe4b22` (multi-site operations).
