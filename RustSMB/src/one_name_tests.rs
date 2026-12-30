//! A made-up server (`MockTransport` of the library) answers, and the tests look at what goes out.

use super::one_name::*;
use super::runtime;
use smb2::client::connection::Connection;
use smb2::msg::close::CloseResponse;
use smb2::msg::create::{CreateAction, CreateRequest, CreateResponse};
use smb2::msg::header::{ErrorResponse, Header};
use smb2::msg::negotiate::NegotiateResponse;
use smb2::msg::query_info::QueryInfoResponse;
use smb2::msg::session_setup::{SessionFlags, SessionSetupResponse};
use smb2::msg::set_info::SetInfoResponse;
use smb2::msg::tree_connect::{ShareType, TreeConnectResponse};
use smb2::pack::{FileTime, Guid, Pack, ReadCursor, Unpack, WriteCursor};
use smb2::transport::MockTransport;
use smb2::types::flags::{Capabilities, ShareCapabilities, ShareFlags};
use smb2::types::status::NtStatus;
use smb2::types::{Command, Dialect, FileId, OplockLevel, SessionId, TreeId};
use smb2::{Session, Tree};
use std::sync::Arc;

const NAME: &str = "folder/.NX-bak-1";
const DAY: u64 = 133_000_000_000_123_456;

fn message(command: Command, status: NtStatus, body: &dyn Pack) -> Vec<u8> {
    let mut header = Header::new_request(command);
    header.flags.set_response();
    header.credits = 64;
    header.status = status;
    header.tree_id = Some(TreeId(1));
    header.session_id = SessionId(7);
    let mut cursor = WriteCursor::new();
    header.pack(&mut cursor);
    body.pack(&mut cursor);
    cursor.into_inner()
}

fn no(command: Command, status: NtStatus) -> Vec<u8> {
    message(command, status, &ErrorResponse { error_context_count: 0, error_data: vec![] })
}

fn opened(size: u64, date: u64, attributes: u32) -> Vec<u8> {
    let file_id = FileId { persistent: 0xabc, volatile: 0xabc };
    let body = CreateResponse {
        oplock_level: OplockLevel::None,
        flags: 0,
        create_action: CreateAction::FileOpened,
        creation_time: FileTime(0),
        last_access_time: FileTime(0),
        last_write_time: FileTime(date),
        change_time: FileTime(0),
        allocation_size: 0,
        end_of_file: size,
        file_attributes: attributes,
        file_id,
        create_contexts: vec![],
    };
    message(Command::Create, NtStatus::SUCCESS, &body)
}

fn told(bytes: &[u8]) -> Vec<u8> {
    message(Command::QueryInfo, NtStatus::SUCCESS, &QueryInfoResponse { output_buffer: bytes.to_vec() })
}

fn number(n: u64) -> Vec<u8> {
    told(&n.to_le_bytes())
}

fn done() -> Vec<u8> {
    message(Command::SetInfo, NtStatus::SUCCESS, &SetInfoResponse)
}

fn closed() -> Vec<u8> {
    let zero = FileTime(0);
    let body = CloseResponse {
        flags: 0,
        creation_time: zero,
        last_access_time: zero,
        last_write_time: zero,
        change_time: zero,
        allocation_size: 0,
        end_of_file: 0,
        file_attributes: 0,
    };
    message(Command::Close, NtStatus::SUCCESS, &body)
}

/// Several answers in one, as a rename gets them.
fn together(answers: &[Vec<u8>]) -> Vec<u8> {
    let mut all = vec![];
    for (i, answer) in answers.iter().enumerate() {
        let mut answer = answer.clone();
        if i + 1 < answers.len() {
            answer.resize(answer.len().div_ceil(8) * 8, 0);
            let next = answer.len() as u32;
            answer[20..24].copy_from_slice(&next.to_le_bytes());
        }
        all.extend_from_slice(&answer);
    }
    all
}

/// A connection with one share, and the number of messages that have gone out until then.
async fn server() -> (Arc<MockTransport>, Connection, Tree, usize) {
    let mock = Arc::new(MockTransport::new());
    mock.enable_auto_rewrite_msg_id();
    let greeting = NegotiateResponse {
        security_mode: Default::default(),
        dialect_revision: Dialect::Smb2_1,
        server_guid: Guid::ZERO,
        capabilities: Capabilities::default(),
        max_transact_size: 65536,
        max_read_size: 65536,
        max_write_size: 65536,
        system_time: 0,
        server_start_time: 0,
        security_buffer: vec![],
        negotiate_contexts: vec![],
    };
    mock.queue_response(message(Command::Negotiate, NtStatus::SUCCESS, &greeting));
    let mut conn = Connection::from_transport(Box::new(mock.clone()), Box::new(mock.clone()), "test");
    conn.negotiate().await.expect("the greeting");
    // A login without a name, so that nothing is signed.
    let mut challenge = b"NTLMSSP\0".to_vec();
    challenge.extend([2, 0, 0, 0, 0, 0, 0, 0, 56, 0, 0, 0]);
    challenge.extend(0xE088_0231u32.to_le_bytes());
    challenge.extend([1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 4, 0, 56, 0, 0, 0]);
    challenge.resize(60, 0);
    for (status, security_buffer) in [(NtStatus::MORE_PROCESSING_REQUIRED, challenge), (NtStatus::SUCCESS, vec![])] {
        let body = SessionSetupResponse { session_flags: SessionFlags(SessionFlags::IS_GUEST), security_buffer };
        mock.queue_response(message(Command::SessionSetup, status, &body));
    }
    Session::setup(&mut conn, "", "", "").await.expect("the login");
    let share = TreeConnectResponse {
        share_type: ShareType::Disk,
        share_flags: ShareFlags::default(),
        capabilities: ShareCapabilities::default(),
        maximal_access: 0x1f_01ff,
    };
    mock.queue_response(message(Command::TreeConnect, NtStatus::SUCCESS, &share));
    let tree = Tree::connect(&mut conn, "share").await.expect("the share");
    let before = mock.sent_count();
    (mock, conn, tree, before)
}

/// What has gone out, one word for each request.
fn sent(mock: &MockTransport, from: usize) -> Vec<Command> {
    let mut all = vec![];
    for message in mock.sent_messages().into_iter().skip(from) {
        let mut at = 0;
        loop {
            let header = Header::unpack(&mut ReadCursor::new(&message[at..])).unwrap();
            all.push(header.command);
            if header.next_command == 0 {
                break;
            }
            at += header.next_command as usize;
        }
    }
    all
}

fn seen(size: u64, date: u64, number: u64) -> Look {
    let modified = seconds(FileTime(date)).map(|text| text.parse().unwrap());
    Look { kind: Kind::File, size, modified, number: real_number(Some(number)) }
}

/// The deletion with these answers: what it says, and whether it was sent.
async fn deletion(seen: Look, answers: Vec<Vec<u8>>) -> (Answer, bool) {
    let (mock, conn, tree, before) = server().await;
    mock.queue_responses(answers);
    let (answer, _) = delete(&conn, &tree, NAME, &seen).await;
    let went = sent(&mock, before);
    assert_eq!(mock.pending_responses(), 0, "every answer was asked for");
    assert_eq!(
        went.iter().filter(|c| **c == Command::Create).count(),
        went.iter().filter(|c| **c == Command::Close).count() + usize::from(matches!(answer, Answer::Gone | Answer::Refused) && went.len() == 1),
        "what was opened is closed"
    );
    (answer, went.contains(&Command::SetInfo))
}

#[test]
fn a_deletion_takes_only_the_file_that_was_looked_at() {
    runtime().block_on(async {
        let old = seen(5000, DAY, 77);
        let refusal = |status| no(Command::Create, status);
        // 1  Still the one from the question.
        let answers = vec![opened(5000, DAY, 0), number(77), done(), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Done, true));
        // 2  Another file with the same size and date.
        let answers = vec![opened(5000, DAY, 0), number(78), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Changed, false));
        // 3  Somebody has saved into it.
        let answers = vec![opened(5001, DAY, 0), number(77), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Changed, false));
        let answers = vec![opened(5000, DAY + 20_000, 0), number(77), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Changed, false));
        // 4  It had a number, and now the server names none.
        let answers = vec![opened(5000, DAY, 0), no(Command::QueryInfo, NtStatus::NOT_SUPPORTED), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Changed, false));
        // 5  A server that never names a number: size and date decide, still through the open file.
        for none in [0, u64::MAX] {
            let answers = vec![opened(5000, DAY, 0), number(none), done(), closed()];
            assert_eq!(deletion(seen(5000, DAY, none), answers).await, (Answer::Done, true));
        }
        // 6  Somebody has it open for writing.   7  A folder has the name.   8  The name is free.
        assert_eq!(deletion(old, vec![refusal(NtStatus::SHARING_VIOLATION)]).await, (Answer::Refused, false));
        assert_eq!(deletion(old, vec![refusal(NtStatus::FILE_IS_A_DIRECTORY)]).await, (Answer::Refused, false));
        assert_eq!(deletion(old, vec![refusal(NtStatus::OBJECT_NAME_NOT_FOUND)]).await, (Answer::Gone, false));
        // 9  The server refuses the deletion.
        let answers = vec![opened(5000, DAY, 0), number(77), no(Command::SetInfo, NtStatus::ACCESS_DENIED), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Refused, true));
    });
}

#[test]
fn a_deletion_without_a_clear_yes_is_not_clear() {
    runtime().block_on(async {
        let old = seen(5000, DAY, 77);
        // The end of the deletion is refused, or the server says that a line behind it has failed.
        let answers = vec![opened(5000, DAY, 0), number(77), done(), no(Command::Close, NtStatus::ACCESS_DENIED)];
        assert_eq!(deletion(old, answers).await, (Answer::Unclear, true));
        let answers = vec![opened(5000, DAY, 0), number(77), no(Command::SetInfo, NtStatus(0xC000_00B5)), closed()];
        assert_eq!(deletion(old, answers).await, (Answer::Unclear, true));
        // The connection breaks after the deletion was sent. It isn't sent again.
        let (mock, conn, tree, before) = server().await;
        mock.queue_responses(vec![opened(5000, DAY, 0), number(77)]);
        let other = mock.clone();
        let breaks = tokio::spawn(async move {
            while !sent(&other, before).contains(&Command::SetInfo) {
                tokio::task::yield_now().await;
            }
            other.close();
        });
        let (answer, _) = delete(&conn, &tree, NAME, &old).await;
        breaks.await.unwrap();
        assert_eq!(answer, Answer::Unclear);
        assert_eq!(sent(&mock, before).iter().filter(|c| **c == Command::SetInfo).count(), 1);
        // It breaks before that: an opening deletes nothing.
        let (mock, conn, tree, before) = server().await;
        mock.close();
        assert_eq!(delete(&conn, &tree, NAME, &old).await.0, Answer::Refused);
        assert!(!sent(&mock, before).contains(&Command::SetInfo));
    });
}

#[test]
fn the_deletion_opens_a_file_and_lets_nobody_write() {
    runtime().block_on(async {
        let (mock, conn, tree, before) = server().await;
        mock.queue_responses(vec![no(Command::Create, NtStatus::SHARING_VIOLATION)]);
        delete(&conn, &tree, NAME, &seen(1, DAY, 1)).await;
        let message = mock.sent_message(before).unwrap();
        let mut cursor = ReadCursor::new(&message);
        Header::unpack(&mut cursor).unwrap();
        let request = CreateRequest::unpack(&mut cursor).unwrap();
        assert_eq!(request.name, "folder\\.NX-bak-1");
        assert_eq!(request.create_options, 0x40 | 0x20_0000, "a file, and no link");
        assert_eq!(request.share_access.0, 1 | 4, "others may read and rename, not write");
    });
}

#[test]
fn a_look_tells_what_the_list_tells() {
    runtime().block_on(async {
        const FOLDER: u32 = 0x10;
        const POINT: u32 = 0x400;
        async fn at(answers: Vec<Vec<u8>>) -> Option<Look> {
            let (mock, conn, tree, _) = server().await;
            mock.queue_responses(answers);
            let look = look(&conn, &tree, "folder/Letter.pdf").await.expect("an answer");
            assert_eq!(mock.pending_responses(), 0);
            look
        }
        let file = at(vec![opened(5000, DAY, 0x20), number(77), closed()]).await.unwrap();
        assert_eq!(file, seen(5000, DAY, 77));
        // The same digits as in the list, and the whole number.
        assert_eq!(seconds(FileTime(DAY)).unwrap(), "1655526400.012");
        assert_eq!(file.json(), "{\"kind\":\"file\",\"size\":5000,\"mtime\":1655526400.012,\"number\":77}");
        let big = at(vec![opened(1, 0, 0), number(0xFFFE_0000_0000_0001), closed()]).await.unwrap();
        assert_eq!(big.json(), "{\"kind\":\"file\",\"size\":1,\"mtime\":null,\"number\":18446181123756130305}");
        // A folder, and a server without numbers.
        let folder = at(vec![opened(0, DAY, FOLDER), number(0), closed()]).await.unwrap();
        assert_eq!((folder.kind, folder.number), (Kind::Folder, None));
        // A link is told as a link. A file that is only stored in another way is a file.
        let tag = |t: u32| told(&[POINT.to_le_bytes(), t.to_le_bytes()].concat());
        let link = at(vec![opened(0, DAY, POINT | FOLDER), tag(0xA000_0003), number(5), closed()]).await.unwrap();
        assert_eq!(link.kind, Kind::Link);
        let stored = at(vec![opened(9, DAY, POINT), tag(0x8000_0013), number(5), closed()]).await.unwrap();
        assert_eq!(stored.kind, Kind::File);
        let silent = at(vec![opened(9, DAY, POINT), no(Command::QueryInfo, NtStatus::NOT_SUPPORTED), number(5), closed()]).await.unwrap();
        assert_eq!(silent.kind, Kind::Link);
        // Nothing there. Every other no is no answer to the question.
        for free in [NtStatus::OBJECT_NAME_NOT_FOUND, NtStatus::OBJECT_PATH_NOT_FOUND, NtStatus::NO_SUCH_FILE] {
            assert_eq!(at(vec![no(Command::Create, free)]).await, None);
        }
        let (mock, conn, tree, _) = server().await;
        mock.queue_response(no(Command::Create, NtStatus::ACCESS_DENIED));
        assert!(look(&conn, &tree, "Letter.pdf").await.is_err());
        mock.close();
        assert!(look(&conn, &tree, "Letter.pdf").await.is_err());
    });
}

#[test]
fn a_rename_is_sent_once_and_a_missing_answer_is_no_refusal() {
    runtime().block_on(async {
        async fn renamed(answer: Option<Vec<u8>>, later: Vec<Vec<u8>>) -> (Answer, usize) {
            let (mock, mut conn, tree, before) = server().await;
            match answer {
                Some(answer) => mock.queue_response(answer),
                // The connection breaks when the rename has gone out.
                None => {
                    let other = mock.clone();
                    tokio::spawn(async move {
                        while !sent(&other, before).contains(&Command::SetInfo) {
                            tokio::task::yield_now().await;
                        }
                        other.close();
                    });
                }
            }
            mock.queue_responses(later);
            let (answer, _) = rename(&mut conn, &tree, "a/Letter.pdf", "a/.NX-bak-1").await;
            (answer, sent(&mock, before).iter().filter(|c| **c == Command::SetInfo).count())
        }
        let yes = together(&[opened(1, DAY, 0), done(), closed()]);
        assert_eq!(renamed(Some(yes), vec![]).await, (Answer::Done, 1));
        // The name is taken, the thing is open somewhere, it isn't there.
        for status in [NtStatus::OBJECT_NAME_COLLISION, NtStatus::ACCESS_DENIED, NtStatus::SHARING_VIOLATION] {
            let taken = together(&[opened(1, DAY, 0), no(Command::SetInfo, status), no(Command::Close, status)]);
            assert_eq!(renamed(Some(taken), vec![closed()]).await, (Answer::Refused, 1));
        }
        let free = NtStatus::OBJECT_NAME_NOT_FOUND;
        let nothing = together(&[no(Command::Create, free), no(Command::SetInfo, free), no(Command::Close, free)]);
        assert_eq!(renamed(Some(nothing), vec![]).await, (Answer::Refused, 1));
        // The connection breaks: nobody knows, and it isn't sent again.
        assert_eq!(renamed(None, vec![]).await, (Answer::Unclear, 1));
        let line = NtStatus(0xC000_00C4);
        let behind = together(&[opened(1, DAY, 0), no(Command::SetInfo, line), no(Command::Close, line)]);
        assert_eq!(renamed(Some(behind), vec![closed()]).await, (Answer::Unclear, 1));
    });
}
