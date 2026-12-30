//! Build 84: one single name on the server, for a Replace that never guesses.
//!
//! - look at one name: kind, size, date with the same digits as in the list, and the server's number of the file,
//! - rename once, telling "no answer" apart from "refused",
//! - delete exactly one file, through its open handle.
//!
//! None of them is sent a second time when the connection breaks. A deletion by name takes whatever has the name when the
//! request arrives. Through an open file it can only take the file that was compared. As long as it is open here, the
//! server lets nobody else write into it, and it refuses the opening while somebody else has it open for writing.

use smb2::client::connection::{Connection, Frame};
use smb2::msg::close::CloseRequest;
use smb2::msg::create::{
    CreateDisposition, CreateRequest, CreateResponse, ImpersonationLevel, ShareAccess,
};
use smb2::msg::query_info::{InfoType, QueryInfoRequest, QueryInfoResponse};
use smb2::msg::set_info::SetInfoRequest;
use smb2::pack::{FileTime, ReadCursor, Unpack};
use smb2::types::flags::FileAccessMask;
use smb2::types::status::NtStatus;
use smb2::types::{Command, FileId, OplockLevel, TreeId};
use smb2::{Error, FileAttributes, ReparseTag, SmbClient, Tree};
use std::time::UNIX_EPOCH;

const FILE_NON_DIRECTORY_FILE: u32 = 0x40;
const FILE_OPEN_REPARSE_POINT: u32 = 0x20_0000;
const FILE_INTERNAL_INFORMATION: u8 = 6;
const FILE_DISPOSITION_INFORMATION: u8 = 13;
const FILE_ATTRIBUTE_TAG_INFORMATION: u8 = 35;

/// What the server says to a rename or a deletion. The numbers go to the app.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Answer {
    /// Renamed, or deleted: and it was this file.
    Done = 0,
    /// Another file, or changed since the look. Nothing has happened.
    Changed = 1,
    /// A clear no. Nothing has happened.
    Refused = 2,
    /// Nothing has this name.
    Gone = 3,
    /// No answer, or none that is clear. The server may have done it, or may still do it.
    Unclear = 4,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Kind {
    File,
    Folder,
    /// Another name for something else: a link or a junction. It is told as itself, not as what it leads to.
    Link,
}

/// Everything that the server tells about one name.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) struct Look {
    pub kind: Kind,
    pub size: u64,
    /// Seconds since 1970, with the digits of the list.
    pub modified: Option<f64>,
    /// The server's own number of the file. Few servers name none, neither here nor in the list.
    pub number: Option<u64>,
}

/// The date as the list writes it. The app compares dates from here with dates from there.
pub(crate) fn seconds(time: FileTime) -> Option<String> {
    let since = time.to_system_time()?.duration_since(UNIX_EPOCH).ok()?;
    Some(format!("{:.3}", since.as_secs_f64()))
}

/// 0 is none, and so is the number that a server gives to every file for which it has none.
pub(crate) fn real_number(number: Option<u64>) -> Option<u64> {
    number.filter(|&n| n != 0 && n != u64::MAX)
}

impl Look {
    pub(crate) fn json(&self) -> String {
        let kind = match self.kind {
            Kind::File => "file",
            Kind::Folder => "folder",
            Kind::Link => "link",
        };
        let or_null = |text: Option<String>| text.unwrap_or_else(|| "null".to_string());
        format!(
            "{{\"kind\":\"{kind}\",\"size\":{},\"mtime\":{},\"number\":{}}}",
            self.size.min(i64::MAX as u64),
            or_null(self.modified.map(|m| format!("{m:.3}"))),
            or_null(self.number.map(|n| n.to_string()))
        )
    }
}

fn refused(status: NtStatus, command: Command) -> Error {
    Error::Protocol { status, command }
}

/// Some servers pass on what happened on a line behind them. Then nobody knows whether it was done.
fn is_unclear(status: NtStatus) -> bool {
    const LINE: [u32; 9] = [
        0xC000_00B5, // io timeout
        0xC000_00BF, // network busy
        0xC000_00C4, // unexpected network error
        0xC000_00D6, // virtual circuit closed
        0xC000_0120, // cancelled
        0xC000_020C, // connection disconnected
        0xC000_020D, // connection reset
        0xC000_0241, // connection aborted
        0xC000_013B, // local disconnect
    ];
    !status.is_error() || LINE.contains(&status.0)
}

fn is_free(status: NtStatus) -> bool {
    matches!(
        status,
        NtStatus::OBJECT_NAME_NOT_FOUND | NtStatus::OBJECT_PATH_NOT_FOUND | NtStatus::NO_SUCH_FILE
    )
}

/// The connection, the share and the path where a name really lies. Behind a link folder of the network's own directory
/// (DFS) that is another share.
pub(crate) async fn place(
    client: &mut SmbClient,
    tree: &Tree,
    path: &str,
) -> Result<(Connection, Tree, String, String), Error> {
    if let Some(link) = client.resolve_dfs_link(tree, path).await? {
        let conn = client.connection_for(&link.tree)?;
        return Ok((conn, link.tree, link.path, link.link_path));
    }
    Ok((client.connection_for(tree)?, tree.clone(), path.to_string(), String::new()))
}

/// The path as it goes to the server, written the same way as the library writes it.
fn wire_name(tree: &Tree, path: &str) -> String {
    let name = smb2::encode_path(path);
    if !tree.is_dfs {
        return name;
    }
    let host = match tree.server.strip_prefix('[').and_then(|rest| rest.split_once(']')) {
        Some((host, _)) => host,
        None => match tree.server.rsplit_once(':') {
            Some((host, port)) if port.parse::<u16>().is_ok() => host,
            _ => &tree.server,
        },
    };
    format!("{host}\\{}\\{name}", tree.share_name)
}

struct Opened {
    file: FileId,
    look: Look,
}

/// Opens a name and tells what it is, without following a link.
async fn open(
    conn: &Connection,
    tree: &Tree,
    path: &str,
    access: u32,
    share: u32,
    options: u32,
) -> Result<Opened, Error> {
    let request = CreateRequest {
        requested_oplock_level: OplockLevel::None,
        impersonation_level: ImpersonationLevel::Impersonation,
        desired_access: FileAccessMask::new(access),
        file_attributes: 0,
        share_access: ShareAccess(share),
        create_disposition: CreateDisposition::FileOpen,
        create_options: options | FILE_OPEN_REPARSE_POINT,
        name: wire_name(tree, path),
        create_contexts: vec![],
    };
    let frame = conn.execute(Command::Create, &request, Some(tree.tree_id)).await?;
    if frame.header.status != NtStatus::SUCCESS {
        return Err(refused(frame.header.status, Command::Create));
    }
    let now = CreateResponse::unpack(&mut ReadCursor::new(&frame.body))?;
    match describe(conn, tree.tree_id, &now).await {
        Ok(look) => Ok(Opened { file: now.file_id, look }),
        Err(error) => {
            close(conn, tree.tree_id, now.file_id).await;
            Err(error)
        }
    }
}

/// Size and date are in the answer to the opening. One question more has the number.
async fn describe(conn: &Connection, tree: TreeId, now: &CreateResponse) -> Result<Look, Error> {
    let attributes = FileAttributes::new(now.file_attributes);
    let mut kind = if attributes.contains(FileAttributes::DIRECTORY) { Kind::Folder } else { Kind::File };
    if attributes.contains(FileAttributes::REPARSE_POINT) {
        // A file that is only stored in another way is a file. When the server doesn't say which it is, it counts as a link.
        let tag = ask(conn, tree, now.file_id, FILE_ATTRIBUTE_TAG_INFORMATION).await?;
        let tag = tag.and_then(|b| b.get(4..8).map(|b| u32::from_le_bytes(b.try_into().unwrap())));
        if tag.is_none_or(|t| ReparseTag(t).is_name_surrogate()) {
            kind = Kind::Link;
        }
    }
    let number = ask(conn, tree, now.file_id, FILE_INTERNAL_INFORMATION).await?;
    let number = number.and_then(|b| b.get(..8).map(|b| u64::from_le_bytes(b.try_into().unwrap())));
    Ok(Look {
        kind,
        size: now.end_of_file,
        modified: seconds(now.last_write_time).and_then(|text| text.parse().ok()),
        number: real_number(number),
    })
}

/// None: the server doesn't tell it. An error: there was no answer.
async fn ask(conn: &Connection, tree: TreeId, file: FileId, class: u8) -> Result<Option<Vec<u8>>, Error> {
    let request = QueryInfoRequest {
        info_type: InfoType::File,
        file_info_class: class,
        output_buffer_length: 8,
        additional_information: 0,
        flags: 0,
        file_id: file,
        input_buffer: vec![],
    };
    let frame = conn.execute(Command::QueryInfo, &request, Some(tree)).await?;
    if frame.header.status != NtStatus::SUCCESS {
        return Ok(None);
    }
    Ok(QueryInfoResponse::unpack(&mut ReadCursor::new(&frame.body)).ok().map(|r| r.output_buffer))
}

async fn close(conn: &Connection, tree: TreeId, file: FileId) -> bool {
    let request = CloseRequest { flags: 0, file_id: file };
    let answer: Result<Frame, Error> = conn.execute(Command::Close, &request, Some(tree)).await;
    answer.is_ok_and(|f| f.header.status == NtStatus::SUCCESS)
}

/// None: nothing has this name.
pub(crate) async fn look(conn: &Connection, tree: &Tree, path: &str) -> Result<Option<Look>, Error> {
    let access = FileAccessMask::FILE_READ_ATTRIBUTES | FileAccessMask::SYNCHRONIZE;
    let share = ShareAccess::FILE_SHARE_READ | ShareAccess::FILE_SHARE_WRITE | ShareAccess::FILE_SHARE_DELETE;
    match open(conn, tree, path, access, share, 0).await {
        Ok(opened) => {
            close(conn, tree.tree_id, opened.file).await;
            Ok(Some(opened.look))
        }
        Err(Error::Protocol { status, command: Command::Create }) if is_free(status) => Ok(None),
        Err(error) => Err(error),
    }
}

/// Sent once. It overwrites nothing.
pub(crate) async fn rename(conn: &mut Connection, tree: &Tree, from: &str, to: &str) -> (Answer, String) {
    match tree.rename(conn, from, to).await {
        Ok(()) => (Answer::Done, String::new()),
        Err(error) => {
            let answer = match &error {
                Error::Protocol { status, .. } if !is_unclear(*status) => Answer::Refused,
                _ => Answer::Unclear,
            };
            (answer, error.to_string())
        }
    }
}

/// Deletes the file that `seen` describes, and nothing else.
pub(crate) async fn delete(conn: &Connection, tree: &Tree, path: &str, seen: &Look) -> (Answer, String) {
    // The number of the file that is open here belongs to this session alone.
    let session = conn.generation();
    // 1  Open it for the deletion, as a file. Others may read it or rename it meanwhile, but not write into it.
    let access = FileAccessMask::DELETE | FileAccessMask::FILE_READ_ATTRIBUTES;
    let share = ShareAccess::FILE_SHARE_READ | ShareAccess::FILE_SHARE_DELETE;
    let opened = match open(conn, tree, path, access, share, FILE_NON_DIRECTORY_FILE).await {
        Ok(opened) => opened,
        Err(Error::Protocol { status, command: Command::Create }) if is_free(status) => {
            return (Answer::Gone, String::new())
        }
        // Whatever went wrong here: an opening deletes nothing.
        Err(error) => return (Answer::Refused, error.to_string()),
    };
    // 2  Is it still the one?
    if seen.kind != Kind::File || seen.modified.is_none() || opened.look != *seen || conn.generation() != session {
        close(conn, tree.tree_id, opened.file).await;
        return (Answer::Changed, String::new());
    }
    // 3  Only then the deletion, for this open file and no name.
    let request = SetInfoRequest {
        info_type: InfoType::File,
        file_info_class: FILE_DISPOSITION_INFORMATION,
        additional_information: 0,
        file_id: opened.file,
        buffer: vec![1],
    };
    let answer = match conn.execute(Command::SetInfo, &request, Some(tree.tree_id)).await {
        Ok(frame) if frame.header.status == NtStatus::SUCCESS => (Answer::Done, String::new()),
        Ok(frame) if !is_unclear(frame.header.status) => {
            (Answer::Refused, refused(frame.header.status, Command::SetInfo).to_string())
        }
        Ok(frame) => (Answer::Unclear, refused(frame.header.status, Command::SetInfo).to_string()),
        Err(error) => (Answer::Unclear, error.to_string()),
    };
    // 4  It goes when the last one closes it.
    let is_closed = close(conn, tree.tree_id, opened.file).await;
    if answer.0 == Answer::Done && !is_closed {
        return (Answer::Unclear, "The server didn't confirm the end of the deletion.".to_string());
    }
    answer
}
