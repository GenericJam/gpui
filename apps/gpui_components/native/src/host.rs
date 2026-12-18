use std::sync::Arc;

use crate::host_contract::{ComponentEvent, ComponentEventError, ComponentEventSink};

pub struct ComponentHost {
    events: Arc<dyn ComponentEventSink>,
}

impl Clone for ComponentHost {
    fn clone(&self) -> Self {
        Self {
            events: self.events.clone(),
        }
    }
}

impl ComponentHost {
    pub fn new(events: Arc<dyn ComponentEventSink>) -> Self {
        Self { events }
    }
    /// Sends `event` to the view; returns its sequence number (`ControlledBinding`).
    pub fn emit(&self, event: ComponentEvent) -> Result<u64, ComponentEventError> {
        self.events.emit(event)
    }
}
