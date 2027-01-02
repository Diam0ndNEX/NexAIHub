//! NexCore on the laptop: the bridge for the app, its guard, and commands to
//! type, all in one program. See cli.rs for what it can do.

mod automations;
mod bridge;
mod chatfiles;
mod chats;
mod chattools;
mod cli;
mod client;
mod config;
mod control;
mod deeds;
mod engine;
mod engines;
mod events;
mod files;
mod guard;
mod home;
mod http;
mod inside;
mod insights;
mod jobs;
mod keeps;
mod laptop;
mod live;
mod logs;
mod os;
mod outbox;
mod projects;
mod pty;
mod sampler;
mod scheduler;
mod screen;
mod security;
mod services;
mod shell;
mod speed;
mod terminals;
mod undo;
mod updates;
mod util;
mod watchdog;
mod windows;

fn main() {
    std::process::exit(cli::main());
}
