//! Resource limits shared by the fields of a GraphQL operation.

pub(crate) const MAX_GRAPHQL_ROOT_FIELDS: usize = 32;
pub(crate) const MAX_GRAPHQL_COLLECTED_FIELDS: usize = 1_024;
pub(crate) const MAX_GRAPHQL_LIST_ITEMS: usize = 2_000;
pub(crate) const ENVELOPE_AND_ERROR_HEADROOM_BYTES: usize = 65_536;
const TOO_LARGE: &str = "PAYLOAD_TOO_LARGE";

pub(crate) struct ExecutionBudget {
    max_object_bytes: u64,
    remaining_content_bytes: u64,
    remaining_list_items: usize,
    prepaid_bucket_items: usize,
    prepaid_object_items: usize,
    remaining_response_bytes: usize,
    remaining_error_headroom: usize,
    halted: bool,
}

impl ExecutionBudget {
    pub(crate) fn new(max_object_bytes: u64, max_response_bytes: usize) -> Self {
        let headroom = max_response_bytes.min(ENVELOPE_AND_ERROR_HEADROOM_BYTES);
        Self {
            max_object_bytes,
            remaining_content_bytes: max_object_bytes,
            remaining_list_items: MAX_GRAPHQL_LIST_ITEMS,
            prepaid_bucket_items: 0,
            prepaid_object_items: 0,
            remaining_response_bytes: max_response_bytes - headroom,
            remaining_error_headroom: headroom.saturating_sub(512),
            halted: false,
        }
    }

    pub(crate) fn remaining_list_items(&self) -> usize {
        self.remaining_list_items
    }

    /// Admits a read before accessing storage; raw bytes are never refunded.
    pub(crate) fn admit_raw_read(
        &mut self,
        slice_len: u64,
        min_encoded_len: usize,
        field_overhead: usize,
    ) -> Result<(), &'static str> {
        let response_len = min_encoded_len
            .checked_add(field_overhead)
            .ok_or(TOO_LARGE)?;
        if self.halted
            || slice_len > self.max_object_bytes
            || slice_len > self.remaining_content_bytes
            || response_len > self.remaining_response_bytes
        {
            return Err(TOO_LARGE);
        }
        self.remaining_content_bytes -= slice_len;
        Ok(())
    }

    pub(crate) fn ensure_response_bytes(&self, bytes: usize) -> Result<(), &'static str> {
        if self.halted || bytes > self.remaining_response_bytes {
            Err(TOO_LARGE)
        } else {
            Ok(())
        }
    }

    pub(crate) fn charge_response_bytes(&mut self, bytes: usize) -> Result<(), &'static str> {
        if self.halted || bytes > self.remaining_response_bytes {
            return Err(TOO_LARGE);
        }
        self.remaining_response_bytes -= bytes;
        Ok(())
    }

    pub(crate) fn charge_list_item(&mut self, serialized_bytes: usize) -> Result<(), &'static str> {
        if self.remaining_list_items == 0 {
            return Err(TOO_LARGE);
        }
        self.charge_response_bytes(serialized_bytes)?;
        self.remaining_list_items -= 1;
        Ok(())
    }

    pub(crate) fn begin_field(&mut self) {
        self.prepaid_bucket_items = 0;
        self.prepaid_object_items = 0;
    }

    pub(crate) fn reserve_object_item(&mut self) -> Result<(), &'static str> {
        self.charge_list_item(0)?;
        self.prepaid_object_items += 1;
        Ok(())
    }

    pub(crate) fn charge_projected_object_item(&mut self) -> Result<(), &'static str> {
        if self.prepaid_object_items > 0 {
            self.prepaid_object_items -= 1;
            Ok(())
        } else {
            self.charge_list_item(0)
        }
    }

    pub(crate) fn reserve_bucket_item(&mut self) -> Result<(), &'static str> {
        self.charge_list_item(0)?;
        self.prepaid_bucket_items += 1;
        Ok(())
    }

    pub(crate) fn charge_projected_bucket_item(&mut self) -> Result<(), &'static str> {
        if self.prepaid_bucket_items > 0 {
            self.prepaid_bucket_items -= 1;
            Ok(())
        } else {
            self.charge_list_item(0)
        }
    }

    /// Returns false and halts execution when an error cannot fit in the budget.
    pub(crate) fn charge_error(&mut self, serialized_bytes: usize) -> bool {
        if self.halted {
            return false;
        }
        let from_response = serialized_bytes.saturating_sub(self.remaining_error_headroom);
        if from_response > self.remaining_response_bytes {
            self.halted = true;
            return false;
        }
        self.remaining_error_headroom = self
            .remaining_error_headroom
            .saturating_sub(serialized_bytes);
        self.remaining_response_bytes -= from_response;
        true
    }
}

/// Exact serialized JSON string length, including quotes, without allocation.
pub(crate) fn json_escaped_str_len(text: &str) -> usize {
    text.bytes().fold(2usize, |length, byte| {
        let encoded = match byte {
            b'"' | b'\\' | b'\x08' | b'\x0c' | b'\n' | b'\r' | b'\t' => 2,
            0..=0x1f => 6,
            _ => 1,
        };
        length.saturating_add(encoded)
    })
}
