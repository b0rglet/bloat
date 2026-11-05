use std::ops::Deref;

/// SDK stores can spawn cleanup from Drop. Opaque FFI handles may be released
/// on a foreign thread, so move their last owners back onto the owning runtime.
pub(super) struct RuntimeValue<T: Send + 'static> {
    value: Option<T>,
    runtime: tokio::runtime::Handle,
}

impl<T: Send + 'static> RuntimeValue<T> {
    pub(super) fn new(value: T) -> Self {
        Self {
            value: Some(value),
            runtime: tokio::runtime::Handle::current(),
        }
    }

    pub(super) fn defer_drop<U: Send + 'static>(&self, value: U) {
        if tokio::runtime::Handle::try_current().is_ok() {
            drop(value);
        } else {
            self.runtime.spawn(async move {
                drop(value);
            });
        }
    }
}

impl<T: Send + 'static> Deref for RuntimeValue<T> {
    type Target = T;
    fn deref(&self) -> &T {
        self.value.as_ref().expect("live runtime value")
    }
}

impl<T: Send + 'static> Drop for RuntimeValue<T> {
    fn drop(&mut self) {
        if let Some(value) = self.value.take() {
            self.defer_drop(value);
        }
    }
}
