# HiveEpoch

A drop-in replacement for the Arma 2 OA DayZ Epoch `HiveExt.dll`, written in Delphi.

It is a port of [icomrade/icomradeHiveEpoch](https://github.com/icomrade/icomradeHiveEpoch) and [vbawol/DayZhiveEpoch](https://github.com/vbawol/DayZhiveEpoch), and it answers every `CHILD:` call the way the original does, so Epoch's SQF doesn't need to change. It also includes a custom query engine (`dbfunctions.ini`) modelled on extDB2 for Arma 3, so you can run your own SQL without ever touching hive code.

## Why use it

- **No runtime dependencies.** No Visual C++ runtime, no `DatabaseMySql.dll` / `DatabasePostgre.dll`, no `libmysql.dll`, no `tbb.dll` / `tbbmalloc.dll`. It's one DLL.
- **Works with current MySQL.** It talks to the server directly instead of through an old bundled MySQL client library, so MySQL 8 and 9 work. If a future version ever breaks it, it's a recompile.
- **Behaves like the original.** Every `CHILD:` call was replayed against the original `HiveExt.dll` on the same database and the replies compared byte for byte. The only exception is `CHILD:502`, whose `WAIT` reply depends on timing. A full object stream of 4,000+ objects produced identical output.
- **Survives a dropped database connection.** If MySQL closes the connection (`wait_timeout`, a MySQL restart, a network blip), the hive reopens it and retries the statement once instead of losing it. Ordinary SQL errors are never retried.
- **Doesn't take your server down.** If the hive can't start (bad config, database unreachable), it returns nothing for that call and tries again on the next one. The original exits the whole process.
- **Unloads cleanly.** In testing, the original DLL hung when it was unloaded (its logger never finished shutting down). This one unloads cleanly, and repeated start/stop cycles were checked for memory leaks.
- **Uses query parameters.** Values are passed to MySQL as parameters instead of being escaped by hand and pasted into the SQL text.

## Installing

1. Download `HiveExt.dll` from [Releases](https://github.com/Dawn-Patrol-Gaming/HiveEpoch/releases).
2. Back up your original `HiveExt.dll`, then replace it with this one, in the same place (your server mod folder).
3. Leave your existing `HiveExt.ini` where it is. The settings are the same as the original's, so nothing needs editing.
4. The hive no longer needs `DatabaseMySql.dll`, `DatabasePostgre.dll`, `tbb.dll`, `tbbmalloc.dll` or the Visual C++ runtime. You can remove them once you're sure nothing else on the server uses them.
5. Start the server and check `HiveExt.log`. You should see two lines like these:

```
HiveExt: [Information] Initializing - DLL Location: ..., Config Dir: ..., DLL Version: ...
Database: [Information] Connected to MySQL database host:3306/yourdb client ver: direct server ver: 8.0.x
```

### Where things go

| File | Location |
|---|---|
| `HiveExt.dll` | your server mod folder, where the original was |
| `HiveExt.ini`, `dbfunctions.ini` | the folder given by `-profiles=`; without `-profiles=`, beside the DLL |
| `HiveExt.log` | same folder as `HiveExt.ini` |
| `template.sqf` (custom object loading only) | beside `HiveExt.dll` |
| object dumps from `CHILD:302` | a `hivedump` folder under the server's working folder (normally the Arma 2 OA folder) |

## Configuration

`HiveExt.ini` uses the same sections and keys as the original. A few things behave better:

- **Logging level can be changed while the server runs.** Edit `[Logger] Level` and the next hive call picks it up, no restart needed. Valid values are `none`, `fatal`, `critical`, `error`, `warning`, `notice`, `information`, `debug` and `trace`. Anything else is ignored.
- **A missing `HiveExt.ini` is reported.** The log names the exact path it looked for, instead of failing later with a confusing connection error.
- **The log file is never wiped.** If the log is open in an editor or being scanned when the hive writes to it, that one line is skipped rather than the whole file being truncated.

### Object dumps (`CHILD:302`)

If you use Epoch's default dump-to-disk object loading, dumps are now written to `hivedump\ObjectData_<instance>_<key>.sqf` instead of loose in the Arma folder. When a server writes a new dump, it deletes its own older ones, matched by instance id, so several servers sharing one Arma install only ever clean up their own files. You don't need to change `server_monitor.sqf`. The legacy one-call-per-object streaming method still works, but it's slow and there's no reason to use it.

## Custom queries (dbfunctions.ini)

Put `dbfunctions.ini` next to `HiveExt.ini` and call it through the same DLL. Any call that doesn't start with `CHILD:` goes to the custom engine. If you don't have a `dbfunctions.ini`, the hive works exactly the same.

Examples, SQF helpers and an example ini are in the [sqf folder](https://github.com/Dawn-Patrol-Gaming/HiveEpoch/blob/main/sqf/readme.md). There are a couple of things in the custom engine that aren't straight SQL; those are explained in the examples.

It has been running on my personal DayZ Epoch servers for many years. The custom engine doesn't queue queries, and I have yet to find a case where it blocks the main Arma thread for any significant amount of time: queries against `object_data` with 12-15k rows and inserts into tables with 100k+ rows haven't caused any noticeable slowdown. If you do run into performance problems, look at your indexes first.

## Testing app

The releases include a small test app that loads `HiveExt.dll` and lets you send it calls the way Arma does, e.g. `CHILD:302:11:false:` or `initialize:true`, and see the reply. It's mostly useful for checking your custom SQL in `dbfunctions.ini`. Put `HiveExt.ini` and `dbfunctions.ini` in the same folder as the DLL when using it.

## Compatibility

- **MySQL:** tested on MySQL 8.0 and 9.
- **MariaDB:** supported by the database driver (Devart UniDAC, through MariaDB 12), but I haven't tested it myself yet.
- **Authentication:** tested with both `mysql_native_password` and `caching_sha2_password` accounts. `caching_sha2_password` is the default for new users on MySQL 8 and later.
- **PostgreSQL:** not supported. It could be added if there's demand.

## Reporting problems

Before opening an issue, set `[Logger] Level = debug` in `HiveExt.ini` (no restart needed), reproduce the problem, and read `HiveExt.log`. Debug logging shows every query, how long it took and how many rows it touched, and most errors say exactly what's wrong. If you still need help, include the relevant part of the log with your issue.

## Building from source

Most people should just use the release DLL. To build it yourself you need:

- Delphi 13 (RAD Studio), building for **Win32** (the Arma 2 server is 32-bit)
- [Devart UniDAC](https://www.devart.com/unidac/) (commercial)
- SysTools (free, from GetIt), used by the custom query engine

Open `query_extension\HiveExt.dproj` and build the Release configuration.

## License

GPL v2, the same as the original hive. The original C++ hive is by Rajko Stojadinovic and the DayZ Epoch / icomrade contributors linked above.
