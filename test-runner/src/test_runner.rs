use candid::{CandidType, Principal};
use hex::decode;
use pocket_ic::CanisterSettings;
use pocket_ic::common::rest::IcpConfig;
use pocket_ic::common::rest::IcpConfigFlag;
use pocket_ic::common::rest::RawEffectivePrincipal;
use pocket_ic::common::rest::RawSenderInfo;
use pocket_ic::{PocketIc, PocketIcBuilder, RejectResponse, call_candid_as};
use serde::Serialize;
use std::collections::HashSet;
use std::path::PathBuf;
use std::str::Chars;
use std::time::Duration;

// Canister Management Commands:
// 1. install <canister_id> <wasm_path> <init_args>
//    - Creates and installs a new canister with the given WASM
//    - init_args can be empty ("") or DIDL-encoded
//
// 2. reinstall <canister_id> <wasm_path> <init_args>
//    - Reinstalls an existing canister with new WASM
//    - Completely resets the canister state
//    - init_args can be empty ("") or DIDL-encoded
//
// 3. upgrade <canister_id> <wasm_path> <upgrade_args>
//    - Upgrades an existing canister with new WASM
//    - Preserves canister state
//    - upgrade_args can be empty ("") or DIDL-encoded
//
// Canister Interaction Commands:
// 1. ingress <canister_id> <method_name> <args>
//    - Makes an ingress call to a canister method
//    - args can be empty ("") or DIDL-encoded
//    - Returns the response or error
//    - Special case: __motoko_stabilize_before_upgrade is a special ingress call
//      used for stabilization before upgrade
//
// 2. query <canister_id> <method_name> <args>
//    - Makes a query call to a canister method
//    - args can be empty ("") or DIDL-encoded
//    - Returns the response or error
//
// 3. submit <canister_id> <method_name> <args>
//    - Submits an ingress call without executing or awaiting it
//    - It executes in the next round, e.g. alongside a due timer
//
// Execution Commands:
// 1. tick <rounds>
//    - Executes that many rounds, advancing time by one second after each
//
// 2. add_cycles <canister_id> <amount>
//    - Deposits cycles into a canister, e.g. to top up a starved one

#[derive(clap::ValueEnum, Debug, Clone, Copy)]
pub enum SubnetType {
    Application,
    System,
}

#[derive(Debug, Clone)]
pub enum TestCommand {
    Install {
        canister_id: String,
        wasm_path: PathBuf,
        init_args: String,
    },
    Reinstall {
        canister_id: String,
        wasm_path: PathBuf,
        init_args: String,
    },
    Upgrade {
        canister_id: String,
        wasm_path: PathBuf,
        upgrade_args: String,
    },
    Ingress {
        canister_id: String,
        method_name: String,
        args: String,
        sender_info: Option<(String, String)>,
    },
    Query {
        canister_id: String,
        method_name: String,
        args: String,
    },
    Submit {
        canister_id: String,
        method_name: String,
        args: String,
    },
    Tick {
        rounds: u64,
    },
    AddCycles {
        canister_id: String,
        amount: u128,
    },
}

#[derive(CandidType, Serialize, Debug, PartialEq)]
pub enum WasmMemoryPersistence {
    /// Preserve heap memory.
    #[serde(rename = "keep")]
    Keep,
    /// Clear heap memory.
    #[serde(rename = "replace")]
    _Replace,
}
#[derive(CandidType, Serialize, Debug, PartialEq)]
pub struct UpgradeFlags {
    pub skip_pre_upgrade: Option<bool>,
    pub wasm_memory_persistence: Option<WasmMemoryPersistence>,
}

#[derive(CandidType, Serialize, Debug, PartialEq)]
pub enum CanisterInstallModeV2 {
    #[serde(rename = "install")]
    Install,
    #[serde(rename = "reinstall")]
    _Reinstall,
    #[serde(rename = "upgrade")]
    Upgrade(Option<UpgradeFlags>),
}

#[derive(CandidType, Serialize, Debug, PartialEq)]
pub struct InstallCodeArgument {
    pub mode: CanisterInstallModeV2,
    pub canister_id: Principal,
    pub wasm_module: Vec<u8>,
    pub arg: Vec<u8>,
}

#[derive(Debug)]
enum Radix {
    Bin = 2,
    Hex = 16,
}

fn parse_escape(chars: &mut Chars<'_>, radix: Radix) -> Result<u8, String> {
    let len = match radix {
        Radix::Bin => 8,
        Radix::Hex => 2,
    };
    let s = chars.take(len).collect::<String>();
    if s.len() >= len {
        u8::from_str_radix(&s, radix as u32).map_err(|e| e.to_string())
    } else {
        Err(format!(
            "Escape sequence for radix {:?} too short: {}",
            radix, s
        ))
    }
}

fn parse_quoted(quoted_str: &str) -> Result<Vec<u8>, String> {
    if !quoted_str.is_ascii() {
        return Err("Only ASCII strings are allowed.".to_string());
    }

    let mut chars = quoted_str.chars();
    let mut res: Vec<u8> = Vec::new();
    let mut escaped = false;

    if Some('"') != chars.next() {
        return Err("Double-quoted string must be enclosed in double quotes.".to_string());
    }

    let mut c = chars.next();
    while let Some(cur) = c {
        if escaped {
            let b = match cur {
                'x' => parse_escape(&mut chars, Radix::Hex)?,
                'b' => parse_escape(&mut chars, Radix::Bin)?,
                '"' => b'"',
                '\\' => b'\\',
                _ => return Err(format!("Illegal escape sequence {}", cur)),
            };
            res.push(b);
            escaped = false;
        } else {
            match cur {
                '\\' => escaped = true,
                '"' => {
                    chars.next(); // consume '"'
                    break;
                }
                _ => res.push(cur as u8),
            }
        }
        c = chars.next();
    }

    if chars.next().is_some() {
        return Err("Trailing characters after string terminator.".to_string());
    }

    Ok(res)
}

fn parse_hex(s: &str) -> Result<Vec<u8>, String> {
    if let Some(s) = s.strip_prefix("0x") {
        decode(s).map_err(|e| e.to_string())
    } else {
        Err(format!("Illegal hex character sequence {}.", s))
    }
}

fn parse_str_args(input_str: &str) -> Result<Vec<u8>, String> {
    if input_str.starts_with('"') {
        parse_quoted(input_str)
    } else {
        parse_hex(input_str)
    }
}

/// The canisters (by id) whose installed module uses enhanced orthogonal
/// persistence. Like the IC's own check, the choice of the
/// `wasm_memory_persistence` upgrade option depends on the installed module.
pub type EopCanisters = HashSet<String>;

fn uses_eop(wasm_bytes: &[u8]) -> bool {
    contains_icp_private_custom_section(wasm_bytes, "enhanced-orthogonal-persistence")
        .unwrap_or(false)
}

/// Records the persistence of a module after its successful installation.
fn record_installed(eop_canisters: &mut EopCanisters, canister_id: &str, eop: bool) {
    if eop {
        eop_canisters.insert(canister_id.to_string());
    } else {
        eop_canisters.remove(canister_id);
    }
}

fn contains_icp_private_custom_section(wasm_binary: &[u8], name: &str) -> Result<bool, String> {
    use wasmparser::{Parser, Payload::CustomSection};

    let icp_section_name = format!("icp:private {}", name);
    let parser = Parser::new(0);
    for payload in parser.parse_all(wasm_binary) {
        if let CustomSection(reader) = payload.map_err(|e| format!("Wasm parsing error: {}", e))?
            && reader.name() == icp_section_name
        {
            return Ok(true);
        }
    }
    Ok(false)
}

trait ResultExtractor {
    fn extract(&self, command: TestCommand) -> String;
}

// For ingress messages (ingress, reinstall, upgrade, install), the output prepends always "ingress Completed: Reply"
// For query messages, the output prepends always "Ok: Reply".
impl ResultExtractor for () {
    fn extract(&self, command: TestCommand) -> String {
        match command {
            TestCommand::Ingress { .. }
            | TestCommand::Reinstall { .. }
            | TestCommand::Upgrade { .. }
            | TestCommand::Install { .. } => "ingress Completed: Reply: 0x4449444c0000".to_string(),
            TestCommand::Query { .. } => "Ok: Reply: 0x4449444c0000".to_string(),
            TestCommand::Submit { .. }
            | TestCommand::Tick { .. }
            | TestCommand::AddCycles { .. } => {
                unreachable!("command has no response")
            }
        }
    }
}

// For ingress messages (ingress, reinstall, upgrade, install), the output prepends always "ingress Completed: Reply"
// For query messages, the output prepends always "Ok: Reply".
impl ResultExtractor for Vec<u8> {
    fn extract(&self, command: TestCommand) -> String {
        let hex_str: String = self.iter().map(|b| format!("{:02x}", b)).collect();
        match command {
            TestCommand::Ingress { .. }
            | TestCommand::Reinstall { .. }
            | TestCommand::Upgrade { .. }
            | TestCommand::Install { .. } => {
                format!("ingress Completed: Reply: 0x{}", hex_str)
            }
            TestCommand::Query { .. } => format!("Ok: Reply: 0x{}", hex_str),
            TestCommand::Submit { .. }
            | TestCommand::Tick { .. }
            | TestCommand::AddCycles { .. } => {
                unreachable!("command has no response")
            }
        }
    }
}

impl TestCommand {
    fn principal_from_text(text: &str) -> Result<Principal, std::io::Error> {
        Principal::from_text(text)
            .map_err(|e| std::io::Error::other(format!("Failed to parse canister id: {}", e)))
    }

    pub fn read_wasm_file(wasm_path: &PathBuf) -> Result<Vec<u8>, std::io::Error> {
        std::fs::read(wasm_path)
            .map_err(|e| std::io::Error::other(format!("Failed to read wasm file: {}", e)))
    }

    fn parse_args(input_str: &str) -> Result<Vec<u8>, std::io::Error> {
        parse_str_args(input_str)
            .map_err(|e| std::io::Error::other(format!("Failed to parse args: {}", e)))
    }

    fn parse_sender_info(inputs: (&str, &str)) -> Result<RawSenderInfo, std::io::Error> {
        Ok(RawSenderInfo {
            signer: TestCommand::parse_args(inputs.0)?,
            info: TestCommand::parse_args(inputs.1)?,
        })
    }

    fn create_canister(&self, server: &mut PocketIc, canister_id: &str) -> std::io::Result<()> {
        let canister_principal = Self::principal_from_text(canister_id)?;
        let sender = Principal::anonymous();
        let result = server.create_canister_with_id(
            Some(sender),
            Some(CanisterSettings {
                controllers: Some(vec![sender, canister_principal]),
                ..Default::default()
            }),
            canister_principal,
        );
        server.add_cycles(canister_principal, 1_000_000_000_000_000);

        if let Err(e) = result {
            return Err(std::io::Error::other(format!(
                "Failed to create canister: {:?}",
                e
            )));
        } else {
            println!(
                "ingress Completed: Reply: 0x4449444c016c01b3c4b1f204680100010a00000000000000000101"
            );
        }
        Ok(())
    }

    fn install_command(
        &self,
        server: &mut PocketIc,
        eop_canisters: &mut EopCanisters,
        canister_id: &str,
        wasm_path: &PathBuf,
        init_args: &str,
    ) -> std::io::Result<()> {
        let wasm_bytes = Self::read_wasm_file(wasm_path)?;
        let eop = uses_eop(&wasm_bytes);
        let args = Self::parse_args(init_args)?;
        let canister_principal = Self::principal_from_text(canister_id)?;
        // server.install_canister(canister_principal, wasm_bytes, args, None);
        // Use the call_candid_as method instead of install_canister because install_canister unwraps() and
        // for some of our tests this leads to a panic.
        // Therefore we need to catch the error and print it.
        let res: Result<(), _> = call_candid_as(
            server,
            Principal::management_canister(),
            RawEffectivePrincipal::CanisterId(canister_principal.as_slice().to_vec()),
            Principal::anonymous(),
            "install_code",
            (InstallCodeArgument {
                mode: CanisterInstallModeV2::Install,
                canister_id: canister_principal,
                wasm_module: wasm_bytes,
                arg: args,
            },),
        );
        if res.is_ok() {
            record_installed(eop_canisters, canister_id, eop);
        }
        println!("{}", self.handle_result_and_get_response(res));
        Ok(())
    }

    // Checks if the result is an error or a proper response.
    // A response can be of type () or Vev<u8>.
    // The error is always a RejectResponse.
    fn handle_result_and_get_response<T: ResultExtractor>(
        &self,
        res: Result<T, RejectResponse>,
    ) -> String {
        match res {
            Ok(t) => t.extract(self.clone()),
            Err(e) => {
                // For ingress messages (ingress, reinstall, upgrade, install), the output prepends always "ingress Completed: Reply"
                // For query messages, the output prepends always "Ok: Reply".
                match &self {
                    TestCommand::Ingress { .. }
                    | TestCommand::Reinstall { .. }
                    | TestCommand::Upgrade { .. }
                    | TestCommand::Install { .. } => {
                        format!("ingress Err: {}: {}", e.error_code, e.reject_message)
                    }
                    TestCommand::Query { .. } => {
                        format!("Err: {}: {}", e.error_code, e.reject_message)
                    }
                    TestCommand::Submit { .. }
                    | TestCommand::Tick { .. }
                    | TestCommand::AddCycles { .. } => unreachable!("command has no response"),
                }
            }
        }
    }

    fn reinstall_command(
        &self,
        server: &mut PocketIc,
        eop_canisters: &mut EopCanisters,
        canister_id: &str,
        wasm_path: &PathBuf,
        init_args: &str,
    ) -> std::io::Result<()> {
        let canister_principal = Self::principal_from_text(canister_id)?;
        let wasm_bytes = Self::read_wasm_file(wasm_path)?;
        let eop = uses_eop(&wasm_bytes);
        let args = Self::parse_args(init_args)?;
        let res = server.reinstall_canister(canister_principal, wasm_bytes, args, None);
        if res.is_ok() {
            record_installed(eop_canisters, canister_id, eop);
        }
        println!("{}", self.handle_result_and_get_response(res));
        Ok(())
    }

    fn upgrade_command(
        &self,
        server: &mut PocketIc,
        eop_canisters: &mut EopCanisters,
        canister_id: &str,
        wasm_path: &PathBuf,
        upgrade_args: &str,
    ) -> std::io::Result<()> {
        let canister_principal = Self::principal_from_text(canister_id)?;
        let wasm_bytes = Self::read_wasm_file(wasm_path)?;
        let args = Self::parse_args(upgrade_args)?;

        // Use the call_candid_as method instead of upgrade_canister.
        // This is important because it will allow us to specify whether the wasm memory
        // can be kept or not.
        // Keep the Wasm memory only from an EOP module to an EOP module. Keeping a
        // classical canister's memory for an EOP module fails on the IC, as that
        // memory is smaller than the minimum the EOP module declares. From an EOP
        // module to a classical one, the IC refuses the omitted option, as intended.
        let new_eop = uses_eop(&wasm_bytes);
        let keep = new_eop && eop_canisters.contains(canister_id);
        let wasm_memory_persistence = if keep {
            Some(UpgradeFlags {
                skip_pre_upgrade: Some(false),
                wasm_memory_persistence: Some(WasmMemoryPersistence::Keep),
            })
        } else {
            Some(UpgradeFlags {
                skip_pre_upgrade: Some(false),
                wasm_memory_persistence: None,
            })
        };
        let arg = InstallCodeArgument {
            mode: CanisterInstallModeV2::Upgrade(wasm_memory_persistence),
            canister_id: canister_principal,
            wasm_module: wasm_bytes,
            arg: args,
        };
        let res: Result<(), _> = call_candid_as(
            server,
            Principal::management_canister(),
            RawEffectivePrincipal::CanisterId(canister_principal.as_slice().to_vec()),
            Principal::anonymous(),
            "install_code",
            (arg,),
        );
        if res.is_ok() {
            record_installed(eop_canisters, canister_id, new_eop);
        }
        println!("{}", self.handle_result_and_get_response(res));
        Ok(())
    }

    fn ingress_command(
        &self,
        server: &mut PocketIc,
        canister_id: &str,
        method_name: &str,
        args: &str,
        sender_info: &Option<(String, String)>,
    ) -> std::io::Result<()> {
        let canister_principal = Self::principal_from_text(canister_id)?;
        let payload = Self::parse_args(args)?;
        let sender_info = if let Some(sender_info) = sender_info {
            Some(Self::parse_sender_info((&sender_info.0, &sender_info.1))?)
        } else {
            None
        };

        let res = match method_name {
            "__motoko_stabilize_before_upgrade" => server.update_call(
                canister_principal,
                Principal::anonymous(),
                method_name,
                payload,
            ),
            "stop_canister" => {
                let principal_bytes = &payload[payload.len() - 10..];
                let principal = Principal::from_slice(principal_bytes);
                let _ = server.stop_canister(principal, None);
                Ok(vec![0x44, 0x49, 0x44, 0x4c, 0x00, 0x00])
            }
            "start_canister" => {
                let principal_bytes = &payload[payload.len() - 10..];
                let principal = Principal::from_slice(principal_bytes);
                let _ = server.start_canister(principal, None);
                Ok(vec![0x44, 0x49, 0x44, 0x4c, 0x00, 0x00])
            }
            _ => {
                // Certain tests are of form await (with_timeout = X) and we need to wait
                // for the call either to be completed or to timeout.
                // We do this by submitting the call and then polling its status.
                let res = if let Some(sender_info) = sender_info {
                    server
                        .submit_call_with_sender_info(
                            canister_principal,
                            Principal::anonymous(),
                            method_name,
                            payload,
                            sender_info,
                        )
                        .map_err(|e| {
                            std::io::Error::other(format!("Failed to submit call: {:?}", e))
                        })?
                } else {
                    server
                        .submit_call(
                            canister_principal,
                            Principal::anonymous(),
                            method_name,
                            payload,
                        )
                        .map_err(|e| {
                            std::io::Error::other(format!("Failed to submit call: {:?}", e))
                        })?
                };

                while server.ingress_status(res.clone()).is_none() {
                    server.tick();
                    server.advance_time(Duration::from_secs(1));
                }
                // Safe to unwrap because we know that the status is not none.
                server.ingress_status(res.clone()).unwrap()
            }
        };

        println!("{}", self.handle_result_and_get_response(res));
        Ok(())
    }

    fn query_command(
        &self,
        server: &mut PocketIc,
        canister_id: &str,
        method_name: &str,
        args: &str,
    ) -> std::io::Result<()> {
        let canister_principal = Self::principal_from_text(canister_id)?;
        let payload = Self::parse_args(args)?;

        let res = server.query_call(
            canister_principal,
            Principal::anonymous(),
            method_name,
            payload,
        );
        println!("{}", self.handle_result_and_get_response(res));
        Ok(())
    }

    fn submit_command(
        &self,
        server: &mut PocketIc,
        canister_id: &str,
        method_name: &str,
        args: &str,
    ) -> std::io::Result<()> {
        let canister_principal = Self::principal_from_text(canister_id)?;
        let payload = Self::parse_args(args)?;
        if let Err(e) = server.submit_call(
            canister_principal,
            Principal::anonymous(),
            method_name,
            payload,
        ) {
            println!("ingress Err: {}: {}", e.error_code, e.reject_message);
        }
        Ok(())
    }

    fn tick_command(&self, server: &mut PocketIc, rounds: u64) -> std::io::Result<()> {
        for _ in 0..rounds {
            server.tick();
            server.advance_time(Duration::from_secs(1));
        }
        Ok(())
    }

    fn add_cycles_command(
        &self,
        server: &mut PocketIc,
        canister_id: &str,
        amount: u128,
    ) -> std::io::Result<()> {
        server.add_cycles(Self::principal_from_text(canister_id)?, amount);
        Ok(())
    }

    pub fn execute(
        &self,
        server: &mut PocketIc,
        eop_canisters: &mut EopCanisters,
    ) -> std::io::Result<()> {
        match self {
            TestCommand::Install {
                canister_id,
                wasm_path,
                init_args,
            } => self.install_command(server, eop_canisters, canister_id, wasm_path, init_args),
            TestCommand::Reinstall {
                canister_id,
                wasm_path,
                init_args,
            } => self.reinstall_command(server, eop_canisters, canister_id, wasm_path, init_args),
            TestCommand::Upgrade {
                canister_id,
                wasm_path,
                upgrade_args,
            } => self.upgrade_command(server, eop_canisters, canister_id, wasm_path, upgrade_args),
            TestCommand::Ingress {
                canister_id,
                method_name,
                args,
                sender_info,
            } => self.ingress_command(server, canister_id, method_name, args, sender_info),
            TestCommand::Query {
                canister_id,
                method_name,
                args,
            } => self.query_command(server, canister_id, method_name, args),
            TestCommand::Submit {
                canister_id,
                method_name,
                args,
            } => self.submit_command(server, canister_id, method_name, args),
            TestCommand::Tick { rounds } => self.tick_command(server, *rounds),
            TestCommand::AddCycles {
                canister_id,
                amount,
            } => self.add_cycles_command(server, canister_id, *amount),
        }?;
        Ok(())
    }
}

pub fn parse_commands(content: &str) -> std::io::Result<Vec<TestCommand>> {
    let mut commands = Vec::new();

    for line in content.lines() {
        let line = line.trim();

        // Skip empty lines and comments
        if line.is_empty() || line.starts_with('#') {
            continue;
        }

        // Parse commands
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }

        let command = match parts[0] {
            // if we encounter a create, just ignore it.
            "create" => continue,
            "install" => {
                if parts.len() != 4 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "install command requires 3 arguments",
                    ));
                }
                TestCommand::Install {
                    canister_id: parts[1].to_string(),
                    wasm_path: PathBuf::from(parts[2]),
                    init_args: parts[3].to_string(),
                }
            }
            "reinstall" => {
                if parts.len() != 4 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "reinstall command requires 3 arguments",
                    ));
                }
                TestCommand::Reinstall {
                    canister_id: parts[1].to_string(),
                    wasm_path: PathBuf::from(parts[2]),
                    init_args: parts[3].to_string(),
                }
            }
            "upgrade" => {
                if parts.len() != 4 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "upgrade command requires 3 arguments",
                    ));
                }
                TestCommand::Upgrade {
                    canister_id: parts[1].to_string(),
                    wasm_path: PathBuf::from(parts[2]),
                    upgrade_args: parts[3].to_string(),
                }
            }
            "ingress" => {
                if parts.len() != 4 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "ingress command requires 3 arguments",
                    ));
                }
                TestCommand::Ingress {
                    canister_id: parts[1].to_string(),
                    method_name: parts[2].to_string(),
                    args: parts[3].to_string(),
                    sender_info: None,
                }
            }
            "ingress_with_caller_info" => {
                if parts.len() != 6 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "ingress command requires 5 arguments",
                    ));
                }
                TestCommand::Ingress {
                    canister_id: parts[1].to_string(),
                    method_name: parts[2].to_string(),
                    args: parts[3].to_string(),
                    sender_info: Some((parts[4].to_string(), parts[5].to_string())),
                }
            }
            "query" => {
                if parts.len() != 4 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "query command requires 3 arguments",
                    ));
                }
                TestCommand::Query {
                    canister_id: parts[1].to_string(),
                    method_name: parts[2].to_string(),
                    args: parts[3].to_string(),
                }
            }
            "submit" => {
                if parts.len() != 4 {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "submit command requires 3 arguments",
                    ));
                }
                TestCommand::Submit {
                    canister_id: parts[1].to_string(),
                    method_name: parts[2].to_string(),
                    args: parts[3].to_string(),
                }
            }
            "tick" => {
                let rounds = match parts[1..] {
                    [n] => n.parse().ok(),
                    _ => None,
                };
                let Some(rounds) = rounds else {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "tick command requires a number of rounds",
                    ));
                };
                TestCommand::Tick { rounds }
            }
            "add_cycles" => {
                let amount = match parts[1..] {
                    [_, n] => n.replace('_', "").parse().ok(),
                    _ => None,
                };
                let Some(amount) = amount else {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "add_cycles command requires a canister id and an amount",
                    ));
                };
                TestCommand::AddCycles {
                    canister_id: parts[1].to_string(),
                    amount,
                }
            }
            _ => {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!("Unknown command: {}", parts[0]),
                ));
            }
        };

        commands.push(command);
    }

    Ok(commands)
}

pub struct TestRunner {
    commands: Vec<TestCommand>,
    subnet_type: SubnetType,
}

impl TestRunner {
    pub fn new(commands: Vec<TestCommand>, subnet_type: SubnetType) -> Self {
        Self {
            commands,
            subnet_type,
        }
    }

    pub fn run(&self) -> std::io::Result<()> {
        forget_stale_server();
        let ic_config = IcpConfig {
            beta_features: Some(IcpConfigFlag::Enabled),
            ..Default::default()
        };
        let mut server = match self.subnet_type {
            SubnetType::Application => PocketIcBuilder::new().with_application_subnet(),
            SubnetType::System => PocketIcBuilder::new()
                .with_system_subnet()
                .with_nns_subnet(),
        }
        .with_icp_config(ic_config)
        .build();

        // Get the first canister id found in the commands.
        let canister_id = self.commands.iter().find_map(|command| match command {
            TestCommand::Install { canister_id, .. }
            | TestCommand::Reinstall { canister_id, .. }
            | TestCommand::Upgrade { canister_id, .. } => Some(canister_id),
            _ => None,
        });
        if let Some(canister_id) = canister_id {
            self.commands[0].create_canister(&mut server, canister_id)?;
        }
        let mut eop_canisters = EopCanisters::new();
        for command in &self.commands {
            command.execute(&mut server, &mut eop_canisters)?;
        }
        Ok(())
    }
}

/// `PocketIcBuilder::build` reuses a running server through
/// `<tmp>/pocket_ic_<pid>.port`. A server outlives the process that started
/// it (until its TTL) and writes `debug.print` output to that process's
/// stderr. A process that got a recycled PID would reuse such a stale server,
/// with correct replies but all `debug.print` output lost. So, once per
/// process, forget any server left behind by an earlier process with our PID.
fn forget_stale_server() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let port_file = std::env::temp_dir().join(format!("pocket_ic_{}.port", std::process::id()));
        let _ = std::fs::remove_file(port_file);
    });
}

pub fn run_cmdline_test(buffer: String, subnet_type: SubnetType) {
    match parse_commands(&buffer) {
        Ok(commands) => {
            let test_runner = TestRunner::new(commands, subnet_type);
            let _ = test_runner.run();
        }
        Err(e) => {
            eprintln!("Error: {}", e);
            std::process::exit(1);
        }
    }
}
