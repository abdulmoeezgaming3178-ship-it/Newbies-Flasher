use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;
use anyhow::{bail, Context, Result};
use md5::{Digest, Md5};
use zip::ZipArchive;

use crate::recovery::RecoveryUI;
use crate::threaded_writer::ThreadedWriter;

const WRITE_BUFFER_SIZE: usize = 8 * 1024 * 1024;

pub fn resolve_block_path(dest_path: &str) -> String {
    if Path::new(dest_path).exists() {
        return dest_path.to_string();
    }

    let alt = if let Some(name) = dest_path.strip_prefix("/dev/block/by-name/") {
        Some(format!("/dev/block/bootdevice/by-name/{}", name))
    } else if let Some(name) = dest_path.strip_prefix("/dev/block/bootdevice/by-name/") {
        Some(format!("/dev/block/by-name/{}", name))
    } else {
        None
    };

    if let Some(ref candidate) = alt {
        if Path::new(candidate).exists() {
            return candidate.clone();
        }
    }

    // Fallback for non-slotted partitions on A/B devices (e.g., cust_a -> cust)
    for base in [dest_path].into_iter().chain(alt.as_deref()) {
        if let Some(stripped) = base.strip_suffix("_a").or_else(|| base.strip_suffix("_b")) {
            if Path::new(stripped).exists() {
                return stripped.to_string();
            }
        }
    }

    dest_path.to_string()
}

pub fn verify_device(ui: &mut RecoveryUI, allowed_devices: &str) -> Result<()> {
    let allowed: Vec<String> = allowed_devices
        .split(',')
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .collect();

    if allowed.is_empty() {
        return Ok(());
    }

    let props = [
        "ro.product.device",
        "ro.build.product",
        "ro.product.vendor.device",
        "ro.product.name",
    ];

    let mut valid = false;
    for prop in &props {
        if let Ok(output) = Command::new("getprop").arg(prop).output() {
            let val = String::from_utf8_lossy(&output.stdout).trim().to_lowercase();
            if val.is_empty() {
                continue;
            }
            if allowed.iter().any(|d| val == *d || val.contains(d.as_str())) {
                valid = true;
                break;
            }
        }
    }

    if !valid {
        ui.ui_print("This ROM is not compatible with your device! Aborting...")?;
        std::process::exit(1);
    }

    Ok(())
}

pub fn exec_binary(ui: &mut RecoveryUI, binary: &str, args: &[&str]) -> Result<bool> {
    let status = Command::new(binary)
        .args(args)
        .status()
        .context(format!("failed to exec {}", binary))?;

    if !status.success() {
        ui.ui_print(&format!("cmd failed: {} {:?}", binary, args))?;
        return Ok(false);
    }
    Ok(true)
}

pub fn exec_capture(binary: &str, args: &[&str]) -> Result<String> {
    let output = Command::new(binary)
        .args(args)
        .output()
        .context(format!("Failed to exec {}", binary))?;

    let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
    Ok(stdout)
}

pub fn package_extract_file(
    archive: &mut ZipArchive<File>,
    zip_path: &str,
    dest_path: &str,
) -> Result<()> {
    let mut entry = archive.by_name(zip_path).context("File not found in zip")?;
    let resolved = if dest_path.starts_with("/dev/block/") {
        resolve_block_path(dest_path)
    } else {
        dest_path.to_string()
    };

    if let Some(parent) = Path::new(&resolved).parent() {
        fs::create_dir_all(parent)?;
    }

    let mut writer = ThreadedWriter::new(resolved, WRITE_BUFFER_SIZE);
    io::copy(&mut entry, &mut writer)?;
    writer.finish()?;
    Ok(())
}

pub fn package_extract_targz(
    archive: &mut ZipArchive<File>,
    zip_path: &str,
    dest_dir: &str,
) -> Result<()> {
    let entry = archive.by_name(zip_path)?;
    let buf_reader = io::BufReader::with_capacity(WRITE_BUFFER_SIZE, entry);
    let tar_stream = flate2::read::GzDecoder::new(buf_reader);
    let mut tar_archive = tar::Archive::new(tar_stream);
    fs::create_dir_all(dest_dir)?;
    tar_archive.unpack(dest_dir)?;
    Ok(())
}

pub fn package_flash_partition(
    ui: &mut RecoveryUI,
    archive: &mut ZipArchive<File>,
    args: &[String],
) -> Result<()> {
    if args.is_empty() {
        return Ok(());
    }

    let method = &args[0];
    let zip_entry = args.get(1).context("Missing zip entry arg")?;
    match method.as_str() {
        "0" => {
            let dest_path = resolve_block_path(args.get(2).context("Missing destination arg")?);
            let mut source = archive.by_name(zip_entry)?;
            let mut writer = ThreadedWriter::new(dest_path, WRITE_BUFFER_SIZE);
            zstd::stream::copy_decode(&mut source, &mut writer)?;
            writer.finish()?;
        }
        "1" => {
            let dest_path = resolve_block_path(args.get(2).context("Missing destination arg")?);
            let source = archive.by_name(zip_entry)?;
            let mut writer = ThreadedWriter::new(dest_path, WRITE_BUFFER_SIZE);
            let mut decoder = flate2::read::GzDecoder::new(source);
            io::copy(&mut decoder, &mut writer)?;
            writer.finish()?;
        }
        "2" => {
            crate::sparse::flash_sparse(ui, archive, args)?;
        }
        _ => {
            ui.ui_print(&format!("Unknown flash method: {}", method))?;
        }
    }
    Ok(())
}

pub fn disable_vbmeta(ui: &mut RecoveryUI, archive: &mut ZipArchive<File>) -> Result<()> {
    let mut bin_path = "/system/bin/avbctl".to_string();

    if !Path::new(&bin_path).exists() {
        if Path::new("/sbin/avbctl").exists() {
            bin_path = "/sbin/avbctl".to_string();
        } else {
            ui.ui_print("avbctl binary not found. Extracting from zip...")?;

            let tmp_path = "/tmp/avbctl";
            package_extract_file(archive, "META-INF/bin/avbctl", tmp_path)?;
            let mut perms = fs::metadata(tmp_path)?.permissions();
            perms.set_mode(0o755);
            fs::set_permissions(tmp_path, perms)?;

            bin_path = tmp_path.to_string();
        }
    }

    ui.ui_print("Checking AVB vbmeta status")?;

    let verity = exec_capture(&bin_path, &["get-verity"])?;
    let verification = exec_capture(&bin_path, &["get-verification"])?;

    ui.ui_print(&format!("- {}", verity))?;
    ui.ui_print(&format!("- {}", verification))?;
    ui.ui_print(" ")?;

    if verity.to_lowercase().contains("disabled") {
        ui.ui_print("AVB vbmeta already disabled, skipping")?;
    } else {
        ui.ui_print("Disabling AVB vbmeta")?;

        let dis_verity = exec_capture(&bin_path, &["--force", "disable-verity"])?;
        let dis_verification = exec_capture(&bin_path, &["--force", "disable-verification"])?;

        ui.ui_print(&format!("- {}", dis_verity))?;
        ui.ui_print(&format!("- {}", dis_verification))?;
        ui.ui_print(" ")?;
    }

    Ok(())
}

pub fn get_active_slot_suffix() -> Result<String> {
    let output = Command::new("getprop")
        .arg("ro.boot.slot_suffix")
        .output()?;
    let mut suffix = String::from_utf8(output.stdout)?.trim().to_string();

    if suffix.is_empty() {
        let output2 = Command::new("getprop").arg("ro.boot.slot").output()?;
        let s = String::from_utf8(output2.stdout)?.trim().to_string();
        if !s.is_empty() {
            suffix = format!("_{}", s);
        }
    }

    Ok(suffix)
}

pub fn set_slot(ui: &mut RecoveryUI, slot_mode: &str) -> Result<()> {
    let status = Command::new("bootctl")
        .arg("set-active-boot-slot")
        .arg(slot_mode)
        .status();

    match status {
        Ok(s) => {
            if !s.success() {
                ui.ui_print("Warning: bootctl returned error.")?;
            }
        }
        Err(_) => {
            ui.ui_print("Warning: bootctl binary not found.")?;
        }
    }
    Ok(())
}

pub fn run_program(ui: &mut crate::recovery::RecoveryUI, args: &[String]) -> Result<()> {
    if args.is_empty() {
        return Ok(());
    }

    let program = &args[0];
    if let Ok(meta) = fs::metadata(program) {
        let mut perms = meta.permissions();
        perms.set_mode(0o755);
        if let Err(e) = fs::set_permissions(program, perms) {
            let _ = ui.ui_print(&format!("Warning: Could not auto-chmod {}: {}", program, e));
        }
    }

    let mut cmd = Command::new(program);
    if args.len() > 1 {
        cmd.args(&args[1..]);
    }

    match cmd.status() {
        Ok(status) => {
            if !status.success() {
                let _ = ui.ui_print(&format!(
                    "Warning: {} exited with code {}",
                    program,
                    status.code().unwrap_or(-1)
                ));
            }
        }
        Err(e) => {
            let _ = ui.ui_print(&format!("Failed to execute {}: {}", program, e));
        }
    }
    Ok(())
}

pub fn verify_md5sum(
    ui: &mut crate::recovery::RecoveryUI,
    archive: &mut ZipArchive<File>,
    file_path: &str,
    md5_path: &str,
) -> Result<()> {
    let mut expected_md5 = String::new();
    {
        let mut md5_entry = match archive.by_name(md5_path) {
            Ok(entry) => entry,
            Err(_) => {
                let msg = format!("Verification failed: {} is missing from the ZIP.", md5_path);
                let _ = ui.ui_print(&msg);
                bail!("{}", msg);
            }
        };
        md5_entry.read_to_string(&mut expected_md5)?;
    }

    let expected_md5 = expected_md5
        .trim()
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_lowercase();

    if expected_md5.is_empty() {
        let msg = format!("Verification failed: {} is empty or invalid.", md5_path);
        let _ = ui.ui_print(&msg);
        bail!("{}", msg);
    }

    let mut hasher = Md5::new();
    {
        let mut file_entry = match archive.by_name(file_path) {
            Ok(entry) => entry,
            Err(_) => {
                let msg = format!("Verification failed: {} not found in ZIP", file_path);
                let _ = ui.ui_print(&msg);
                bail!("{}", msg);
            }
        };

        let mut buffer = vec![0u8; 2 * 1024 * 1024];
        loop {
            let bytes_read = file_entry.read(&mut buffer)?;
            if bytes_read == 0 {
                break;
            }
            hasher.update(&buffer[..bytes_read]);
        }
    }

    let result = hasher.finalize();

    let mut actual_md5 = String::with_capacity(32);
    for byte in result {
        actual_md5.push_str(&format!("{:02x}", byte));
    }

    if expected_md5 != actual_md5 {
        let msg = format!(
            "MD5 mismatch for {}. ZIP is corrupted! Aborting...",
            file_path
        );
        let _ = ui.ui_print(&msg);
        bail!("{}", msg);
    }
    Ok(())
}
