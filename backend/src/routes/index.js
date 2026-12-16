const express = require("express");

const router = express.Router();

// Health check
router.get("/health", (req, res) => {
    res.status(200).json({
        success: true,
        message: "OnDo Backend is running",
        status: "healthy"
    });
});

module.exports = router;