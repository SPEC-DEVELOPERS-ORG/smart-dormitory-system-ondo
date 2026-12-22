

document.addEventListener("DOMContentLoaded", () => {
  // 1. Mobile Navigation Toggle
  const menuToggle = document.getElementById("menuToggle");
  const navMenu = document.getElementById("navMenu");

  if (menuToggle && navMenu) {
    menuToggle.addEventListener("click", () => {
      const isOpen = navMenu.classList.toggle("open");
      menuToggle.setAttribute("aria-expanded", String(isOpen));
    });

    // Close mobile menu when a nav link is clicked
    navMenu.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", () => {
        navMenu.classList.remove("open");
        menuToggle.setAttribute("aria-expanded", "false");
      });
    });
  }

  // 2. Interactive FAQ Accordion
  const faqItems = document.querySelectorAll(".faq-item");

  faqItems.forEach((item) => {
    const questionBtn = item.querySelector(".faq-question");

    if (questionBtn) {
      questionBtn.addEventListener("click", () => {
        const isCurrentlyActive = item.classList.contains("active");

        item.classList.toggle("active");
        questionBtn.setAttribute("aria-expanded", String(!isCurrentlyActive));
      });
    }
  });
});
// additonal
  // 3. Apply for a Bed Modal
  const applyModal = document.getElementById("applyModal");
  const applyTriggers = document.querySelectorAll('a[href="#apply"]');
  const closeApplyModal = document.getElementById("closeApplyModal");
  const cancelApplyBtn = document.getElementById("cancelApplyBtn");
  const applyForm = document.getElementById("applyForm");
  const applyStatus = document.getElementById("applyStatus");

  const openModal = (e) => {
    e.preventDefault();
    applyModal.classList.add("open");
    applyModal.setAttribute("aria-hidden", "false");
  };

  const closeModal = () => {
    applyModal.classList.remove("open");
    applyModal.setAttribute("aria-hidden", "true");
    applyStatus.hidden = true;
  };

  if (applyModal) {
    applyTriggers.forEach((btn) => btn.addEventListener("click", openModal));
    closeApplyModal?.addEventListener("click", closeModal);
    cancelApplyBtn?.addEventListener("click", closeModal);

    // Close when clicking outside the modal box
    applyModal.addEventListener("click", (e) => {
      if (e.target === applyModal) closeModal();
    });

    // Handle form submission
    applyForm?.addEventListener("submit", (e) => {
      e.preventDefault();
      const studentId = document.getElementById("studentId").value.trim();
      applyStatus.textContent = `Eligibility passed for ${studentId}. Your bed application has been submitted!`;
      applyStatus.hidden = false;
      applyForm.reset();
    });
  }
// second additon
// Open matching modal for any anchor link pointing to a .modal-backdrop
document.querySelectorAll('a[href^="#"]').forEach((link) => {
  link.addEventListener("click", (e) => {
    const targetId = link.getAttribute("href").slice(1);
    const modal = document.getElementById(targetId);

    if (modal && modal.classList.contains("modal-backdrop")) {
      e.preventDefault();
      modal.classList.add("open");
      modal.setAttribute("aria-hidden", "false");
    }
  });
});

// Close modal on X button or outside click
document.querySelectorAll(".modal-backdrop").forEach((modal) => {
  modal.addEventListener("click", (e) => {
    if (e.target === modal || e.target.hasAttribute("data-close")) {
      modal.classList.remove("open");
      modal.setAttribute("aria-hidden", "true");
    }
  });
});
document.querySelectorAll('.faq-question').forEach((button) => {
  button.addEventListener('click', () => {
    const faqItem = button.closest('.faq-item');
    const icon = button.querySelector('.faq-icon');
    const isOpen = faqItem.classList.toggle('active');

    button.setAttribute('aria-expanded', isOpen);
    icon.textContent = isOpen ? '−' : '+';
  });
});
// 3bbnn